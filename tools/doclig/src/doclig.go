package main

import (
	"doclig/src/action"
	_ "embed"
	"fmt"
	"os"
	"runtime"
	"strings"
)

//go:embed VERSION.txt
var version string

func main() {
	version = strings.TrimSuffix(version, "\n")
	version = strings.TrimSuffix(version, "\r") // windows
	args := HandleArgs()
	if *args.Action == "check-image" && *args.OutFormat == "json" {
		exitOnError(action.CheckImage(args.Image, true))
		return
	}
	fmt.Printf("doclig version: %s (%s)\n", version, runtime.Version())

	if *args.Action == "pull" {
		action.PullImage(args.Image, args.User, args.Password)
	} else if *args.Action == "copy" {
		// action.CopyContents(args.Image, args.SourcePaths, args.DestinationPath, args.OutFormat)
		exitOnError(action.CopyContents(args.Image, args.SourcePaths, args.DestinationPath, args.OutFormat))
	} else if *args.Action == "check-image" {
		exitOnError(action.CheckImage(args.Image, false))
	} else if *args.Action == "ls" {
		exitOnError(action.ListFiles(args.Image, args.Dir, args.Depth))
	} else if *args.Action == "prune" {
		action.PruneImages()
	} else if *args.Action == "serve" {
		action.Serve(args.ListenAddr)
	}
}

func exitOnError(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "Error:", err)
		os.Exit(1)
	}
}
