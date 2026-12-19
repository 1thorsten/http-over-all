package action

import (
	"context"
	"encoding/json"
	"fmt"
	"os"

	"github.com/moby/moby/client"
)

// CheckImage check whether the specified image exists or not
func CheckImage(image *string, jsonOutput bool) error {
	cli, err := client.New(client.FromEnv)
	if err != nil {
		return err
	}
	defer cli.Close()
	ctx := context.Background()
	inspect, err := cli.ImageInspect(ctx, *image)
	if err != nil {
		return err
	}

	name := *image
	if len(inspect.RepoTags) > 0 {
		name = inspect.RepoTags[0]
	}
	var digest string
	if len(inspect.RepoDigests) > 0 {
		digest = inspect.RepoDigests[0]
	}
	if jsonOutput {
		return json.NewEncoder(os.Stdout).Encode(struct {
			Type       string `json:"type"`
			ImageID    string `json:"image_id"`
			CreatedAt  string `json:"created_at"`
			RepoDigest string `json:"repo_digest,omitempty"`
		}{"docker", inspect.ID, inspect.Created, digest})
	}
	fmt.Printf("Check-Image: '%s' exists.\nId: %s\nDigest: %s\n", name, inspect.ID, digest)
	return nil
}
