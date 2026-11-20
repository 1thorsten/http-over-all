package action

import (
	"archive/tar"
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"sort"
	"strings"
	"time"

	"doclig/src/dockerutil"

	"github.com/moby/moby/client"
)

type lsNode struct {
	name     string
	isDir    bool
	linkname string
	children map[string]*lsNode
}

func newLsNode(name string) *lsNode {
	return &lsNode{name: name, children: map[string]*lsNode{}}
}

// ListFiles gibt den Dateibaum eines Images ab startDir aus.
// maxDepth < 0 bedeutet unbegrenzt, 0 zeigt nur das Startverzeichnis selbst.
func ListFiles(image *string, startDir *string, maxDepth *int) error {
	start := path.Clean("/" + strings.TrimSpace(*startDir))

	ctx, cancel := dockerutil.NewContext(10 * time.Minute)
	defer cancel()

	cli, err := client.New(client.FromEnv)
	if err != nil {
		return err
	}
	defer cli.Close()

	id, cleanup, err := dockerutil.NewImageContainer(ctx, cli, *image, "ls-")
	if err != nil {
		return err
	}
	defer cleanup()

	result, err := cli.CopyFromContainer(ctx, id, client.CopyFromContainerOptions{SourcePath: start})
	if err != nil {
		return fmt.Errorf("ls %q: %w", start, err)
	}

	root, readErr := buildTree(result.Content, start, *maxDepth)
	if err := errors.Join(readErr, result.Content.Close()); err != nil {
		return fmt.Errorf("ls %q: %w", start, err)
	}

	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()

	fmt.Fprintln(w, start)
	printTree(w, root, "")
	return nil
}

// entryParts liefert die Pfadkomponenten eines tar-Eintrags relativ zu start.
// Docker liefert die Namen relativ zum Elternverzeichnis von start, z.B. bei
// start=/etc: "etc/", "etc/passwd". Bei start=/ fehlt dieses Präfix.
// Leere Rückgabe = der Startpfad selbst.
func entryParts(name, start string) []string {
	clean := path.Clean(strings.TrimPrefix(name, "/"))
	if clean == "." {
		return nil
	}
	parts := strings.Split(clean, "/")
	if start != "/" {
		parts = parts[1:]
	}
	return parts
}

// buildTree liest nur die tar-Header, die Dateiinhalte werden übersprungen.
func buildTree(r io.Reader, start string, depthLimit int) (*lsNode, error) {
	root := newLsNode(start)
	root.isDir = true

	tr := tar.NewReader(r)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return root, nil
		}
		if err != nil {
			return nil, err
		}

		parts := entryParts(hdr.Name, start)
		if len(parts) == 0 {
			root.isDir = hdr.Typeflag == tar.TypeDir
			if hdr.Typeflag == tar.TypeSymlink {
				root.linkname = hdr.Linkname
			}
			continue
		}
		if depthLimit >= 0 && len(parts) > depthLimit {
			continue
		}

		cur := root
		for i, p := range parts {
			child, ok := cur.children[p]
			if !ok {
				child = newLsNode(p)
				child.isDir = true // Zwischenknoten sind Verzeichnisse
				cur.children[p] = child
			}
			if i == len(parts)-1 {
				child.isDir = hdr.Typeflag == tar.TypeDir
				if hdr.Typeflag == tar.TypeSymlink {
					child.linkname = hdr.Linkname
				}
			}
			cur = child
		}
	}
}

func printTree(w io.Writer, n *lsNode, prefix string) {
	names := make([]string, 0, len(n.children))
	for name := range n.children {
		names = append(names, name)
	}
	sort.Strings(names)

	for i, name := range names {
		c := n.children[name]
		branch, next := "├── ", "│   "
		if i == len(names)-1 {
			branch, next = "└── ", "    "
		}

		label := c.name
		switch {
		case c.linkname != "":
			label += " -> " + c.linkname
		case c.isDir:
			label += "/"
		}
		fmt.Fprintln(w, prefix+branch+label)
		printTree(w, c, prefix+next)
	}
}
