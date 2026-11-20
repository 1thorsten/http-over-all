// Package dockerutil enthält gemeinsam genutzte Helfer der doclig-Actions.
package dockerutil

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/moby/moby/api/types/container"
	"github.com/moby/moby/client"
)

// TimeTrack gibt die Dauer aus, wenn sie min überschreitet.
func TimeTrack(start time.Time, name string, min time.Duration) {
	if elapsed := time.Since(start); elapsed > min {
		fmt.Printf("%s took %s\n", name, elapsed)
	}
}

// NewContext liefert einen Context, der nach timeout oder bei SIGINT/SIGTERM endet.
func NewContext(timeout time.Duration) (context.Context, context.CancelFunc) {
	sigCtx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	ctx, cancel := context.WithTimeout(sigCtx, timeout)
	return ctx, func() {
		cancel()
		stop()
	}
}

func randomSuffix() (string, error) {
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// NewImageContainer legt einen (ungestarteten) Container für das Image an.
// Der Name lautet <namePrefix>-<16 Hex-Zeichen>. CopyFromContainer funktioniert
// auch ohne laufenden Container. cleanup entfernt den Container und nutzt dafür
// einen eigenen Context, damit es auch nach Timeout oder Abbruch klappt.
func NewImageContainer(ctx context.Context, cli *client.Client, image, namePrefix string) (string, func(), error) {
	suffix, err := randomSuffix()
	if err != nil {
		return "", nil, err
	}

	resp, err := cli.ContainerCreate(ctx, client.ContainerCreateOptions{
		Image: image,
		Name:  namePrefix + "-" + suffix,
		Config: &container.Config{
			// Wird nie ausgeführt (Container wird nicht gestartet). Verhindert
			// "No command specified" bei Images ohne CMD/ENTRYPOINT.
			Cmd: []string{"/doclig-noop"},
			Labels: map[string]string{
				"docon.v1": `{"control":"false","console":"false","show":"false"}`,
			},
		},
	})
	if err != nil {
		return "", nil, fmt.Errorf("create container for %s: %w", image, err)
	}

	cleanup := func() {
		cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer cancel()
		if _, err := cli.ContainerRemove(cctx, resp.ID, client.ContainerRemoveOptions{Force: true}); err != nil {
			fmt.Printf("Warn: could not remove container %s: %v\n", resp.ID, err)
		}
	}
	return resp.ID, cleanup, nil
}
