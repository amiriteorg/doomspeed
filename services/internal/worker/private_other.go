//go:build !linux

package worker

// KeepPrivate only does something on Linux, where workers are meant to run.
func KeepPrivate() error { return nil }
