package action

import (
	"archive/tar"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"doclig/src/dockerutil"

	"github.com/moby/moby/client"
)

// removeIfExists macht erneute Läufe idempotent (read-only Dateien, alte Symlinks).
func removeIfExists(root *os.Root, name string) error {
	if err := root.Remove(name); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

type dirMeta struct {
	name  string
	mode  fs.FileMode
	atime time.Time
	mtime time.Time
}

// destPrefix liefert den Elternpfad des Quellpfads relativ zur Wurzel,
// z.B. "/usr/bin" -> "usr", "/bin" -> "", "/" -> "".
// Docker liefert die tar-Einträge relativ zum Basisnamen, daher wird der
// Elternpfad beim Entpacken wieder vorangestellt.
func destPrefix(srcPath string) string {
	return strings.TrimPrefix(path.Dir(path.Clean("/"+srcPath)), "/")
}

// untar extrahiert einen tar-Stream sicher in dst (os.Root verhindert Traversal
// auch über Symlinks). Allen Einträgen wird prefix vorangestellt.
// Verzeichnis-Modi und -Zeiten werden erst am Ende gesetzt.
func untar(dst string, r io.Reader, prefix string) error {
	root, err := os.OpenRoot(dst)
	if err != nil {
		return err
	}
	defer root.Close()

	var dirs []dirMeta
	tr := tar.NewReader(r)

loop:
	for {
		header, err := tr.Next()
		switch {
		case err == io.EOF:
			break loop
		case err != nil:
			return err
		}

		clean := filepath.Clean(header.Name)
		if !filepath.IsLocal(clean) {
			return fmt.Errorf("unsafe path in tar archive: %q", header.Name)
		}
		name := filepath.Join(prefix, clean)

		switch header.Typeflag {
		case tar.TypeDir:
			if err := root.MkdirAll(name, 0o755); err != nil {
				return err
			}
			dirs = append(dirs, dirMeta{name, header.FileInfo().Mode().Perm(), header.AccessTime, header.ModTime})

		case tar.TypeReg:
			start := time.Now()
			if dir := filepath.Dir(name); dir != "." {
				if err := root.MkdirAll(dir, 0o755); err != nil {
					return err
				}
			}
			if err := removeIfExists(root, name); err != nil {
				return err
			}

			perm := header.FileInfo().Mode().Perm()
			f, err := root.OpenFile(name, os.O_CREATE|os.O_WRONLY|os.O_EXCL, perm|0o200)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(f, tr)
			closeErr := f.Close()
			if err := errors.Join(copyErr, closeErr); err != nil {
				return err
			}
			if err := root.Chmod(name, perm); err != nil {
				fmt.Printf("Warn: chmod failed: %s: %v\n", name, err)
			}
			if err := root.Chtimes(name, header.AccessTime, header.ModTime); err != nil {
				fmt.Printf("Warn: change access and modification times failed: %s: %v\n", name, err)
			}
			dockerutil.TimeTrack(start, "file: "+name+" ("+strconv.FormatInt(header.Size/1024, 10)+"kb)", 100*time.Millisecond)

		case tar.TypeSymlink:
			if dir := filepath.Dir(name); dir != "." {
				if err := root.MkdirAll(dir, 0o755); err != nil {
					return err
				}
			}
			if err := removeIfExists(root, name); err != nil {
				return err
			}
			// Das Ziel wird nicht geprüft, beim Folgen schützt os.Root.
			if err := root.Symlink(header.Linkname, name); err != nil {
				return err
			}

		case tar.TypeLink:
			linkClean := filepath.Clean(header.Linkname)
			if !filepath.IsLocal(linkClean) {
				return fmt.Errorf("unsafe hardlink target in tar archive: %q", header.Linkname)
			}
			target := filepath.Join(prefix, linkClean)
			if dir := filepath.Dir(name); dir != "." {
				if err := root.MkdirAll(dir, 0o755); err != nil {
					return err
				}
			}
			if err := removeIfExists(root, name); err != nil {
				return err
			}
			if err := root.Link(target, name); err != nil {
				return err
			}

		default:
			fmt.Printf("Warn: skipped unsupported entry type %q: %s\n", header.Typeflag, name)
		}
	}

	// Tiefste Verzeichnisse zuerst, damit Eltern-mtimes nicht überschrieben werden.
	for i := len(dirs) - 1; i >= 0; i-- {
		d := dirs[i]
		if err := root.Chmod(d.name, d.mode); err != nil {
			fmt.Printf("Warn: chmod failed: %s: %v\n", d.name, err)
		}
		if err := root.Chtimes(d.name, d.atime, d.mtime); err != nil {
			fmt.Printf("Warn: change access and modification times failed: %s: %v\n", d.name, err)
		}
	}
	return nil
}

func copyTar(dst, srcPath string, r io.Reader) (string, error) {
	base := strings.ReplaceAll(strings.Trim(path.Clean("/"+srcPath), "/"), "/", "_")
	if base == "" {
		base = "root"
	}

	target := filepath.Join(dst, base+".tar")
	fmt.Printf("Out-File: %s\n", target)

	f, err := os.Create(target)
	if err != nil {
		return "", err
	}
	_, copyErr := io.Copy(f, r)
	closeErr := f.Close()
	if err := errors.Join(copyErr, closeErr); err != nil {
		_ = os.Remove(target) // keine halbe Datei zurücklassen
		return "", err
	}
	return target, nil
}

// CopyContents kopiert die angegebenen Pfade aus einem Image zum Ziel.
// Im Modus "files" bleibt die Pfadstruktur erhalten (/usr/bin -> dst/usr/bin).
func CopyContents(image *string, srcPaths []string, dst *string, outFormat *string) error {
	if *dst == "" {
		return errors.New("missing destination (-dst)")
	}
	if *outFormat != "files" && *outFormat != "tar" {
		return fmt.Errorf("invalid out-fmt %q (files, tar)", *outFormat)
	}
	if err := os.MkdirAll(*dst, 0o755); err != nil {
		return err
	}

	ctx, cancel := dockerutil.NewContext(10 * time.Minute)
	defer cancel()

	cli, err := client.New(client.FromEnv)
	if err != nil {
		return err
	}
	defer cli.Close()

	id, cleanup, err := dockerutil.NewImageContainer(ctx, cli, *image, "copy-contents")
	if err != nil {
		return err
	}
	defer cleanup()

	fmt.Printf("CopyContents: %v -> %s\n", srcPaths, *dst)

	for _, srcPath := range srcPaths {
		trimmedPath := strings.TrimSpace(srcPath)

		result, err := cli.CopyFromContainer(ctx, id, client.CopyFromContainerOptions{SourcePath: trimmedPath})
		if err != nil {
			return fmt.Errorf("copy %q: %w", trimmedPath, err)
		}

		start := time.Now()

		if *outFormat == "tar" {
			target, copyErr := copyTar(*dst, trimmedPath, result.Content)
			if err := errors.Join(copyErr, result.Content.Close()); err != nil {
				return fmt.Errorf("copy %q: %w", trimmedPath, err)
			}
			dockerutil.TimeTrack(start, fmt.Sprintf("Copy [%s] to %s", trimmedPath, target), time.Microsecond)
			continue
		}

		extractErr := untar(*dst, result.Content, destPrefix(trimmedPath))
		if err := errors.Join(extractErr, result.Content.Close()); err != nil {
			return fmt.Errorf("untar %q: %w", trimmedPath, err)
		}
		dockerutil.TimeTrack(start, fmt.Sprintf("Untar [%s]", trimmedPath), time.Microsecond)
	}
	return nil
}
