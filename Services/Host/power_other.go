//go:build !darwin

package main

func newPowerController(dir string, remote bool) *powerController {
	return &powerController{dir: dir, remote: remote}
}
