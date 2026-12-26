module main

// No timer fd here: see timer_linux.c.v.
fn open_timer(ms int, every bool) int {
	return -1
}

fn timer_fired(fd int) {}
