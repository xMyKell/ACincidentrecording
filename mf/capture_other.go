//go:build !windows

package main

import "errors"

func runCapture(args []string) error { return errors.New("Windows only") }

func runPause(args []string) error { return errors.New("Windows only") }
