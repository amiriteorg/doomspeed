package worker

import "syscall"

// KeepPrivate stops other processes of the same user from reading this one's memory and environment. Agents run as that
// user, and the worker's token is in there.
func KeepPrivate() error {
	const setDumpable = 4 // PR_SET_DUMPABLE
	if _, _, err := syscall.RawSyscall(syscall.SYS_PRCTL, setDumpable, 0, 0); err != 0 {
		return err
	}
	return nil
}
