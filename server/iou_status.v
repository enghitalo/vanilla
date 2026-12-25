module server

// IouStatus says whether this process can run the io_uring backend and, when
// it cannot, why (see iou_backend_status).
pub enum IouStatus {
	available        // every worker's ring can be set up
	disabled_by_env  // VANILLA_NO_IOURING is set
	unsupported      // the kernel has no io_uring (ENOSYS), or the system is not Linux
	blocked          // the kernel refuses this process (EPERM): kernel.io_uring_disabled, or a seccomp policy
	ring_init_failed // io_uring is there, but not every worker's ring fits (ENOMEM: `ulimit -l`; EMFILE...)
}

// IouProbe is one run of the availability probe: the verdict and what it was
// based on.
struct IouProbe {
	status IouStatus
	error  string // the first failure's errno by name ('ENOMEM'), '' when none
	rings  int    // how many came up before it
	wanted int    // how many the backend needs: one per worker
	sysctl int    // kernel.io_uring_disabled, read only when blocked
}

// iou_backend_available reports whether the io_uring backend can run in this
// process, right now, with one ring per worker: iou_backend_status() ==
// .available. Choose the backend with it, since the server itself never falls
// back; a check, not a reservation (rings the user's other processes set up
// afterwards still count).
pub fn iou_backend_available() bool {
	return iou_backend_status() == .available
}

// iou_backend_status is iou_backend_available with the reason. It sets up one
// small ring per worker and closes them, so call it at startup, not per
// request.
pub fn iou_backend_status() IouStatus {
	return iou_probe().status
}

// iou_unavailable_reason says in words why the io_uring backend cannot run in
// this process, for a log line: 'ring init failed: ENOMEM at ring 5
// of 16'. '' when it can. It runs the same probe as iou_backend_status.
pub fn iou_unavailable_reason() string {
	return iou_probe().reason()
}

fn iou_probe() IouProbe {
	$if linux {
		return iou_probe_linux()
	} $else {
		return IouProbe{
			status: .unsupported
		}
	}
}

fn (p IouProbe) reason() string {
	return match p.status {
		.available {
			''
		}
		.disabled_by_env {
			'disabled by VANILLA_NO_IOURING'
		}
		.unsupported {
			if p.error == '' {
				'not a Linux system'
			} else {
				'not supported: ${p.error}, a kernel without io_uring or a seccomp policy that hides it'
			}
		}
		.blocked {
			match p.sysctl {
				2 { 'blocked: ${p.error}, kernel.io_uring_disabled=2' }
				1 {
					'blocked: ${p.error}, kernel.io_uring_disabled=1 and the process is not in kernel.io_uring_group'
				}
				else { 'blocked: ${p.error}, a seccomp policy (a container, a hosted CI runner)' }
			}
		}
		.ring_init_failed {
			'ring init failed: ${p.error} at ring ${p.rings + 1} of ${p.wanted}'
		}
	}
}
