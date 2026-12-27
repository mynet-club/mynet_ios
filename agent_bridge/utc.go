package main

import "C"
import (
	"github.com/mynet-club/mynet_agent/mobilebridge"
	"unsafe"
)

var utcRuntime mobilebridge.UTC

// V2 returns -1 for refusal, 0 for ordinary 1 for a managed launch, 2 for explicit pause.
// The host supplies the buffer. No Go pointer or owned string escapes.
//
//export MynetUTCPrepareV2
func MynetUTCPrepareV2(dir, boot *C.char, managed, capable C.int, path *C.char, capacity C.int, gen *C.ulonglong, history *C.int) C.int {
	if dir == nil || boot == nil || path == nil || capacity <= 0 || gen == nil || history == nil {
		return -1
	}
	*gen, *history = 0, 0
	code, g, h := utcRuntime.Prepare(C.GoString(dir), C.GoString(boot), managed != 0, capable != 0 && isAppExtensionProcess(), false, unsafe.Slice((*byte)(unsafe.Pointer(path)), int(capacity)))
	*gen = C.ulonglong(g)
	if h {
		*history = 1
	}
	return C.int(code)
}

//export MynetUTCTickV2
func MynetUTCTickV2(gen C.ulonglong, running C.int, stage *C.int) C.int {
	if stage == nil {
		return -1
	}
	state, step := utcRuntime.Tick(uint64(gen), running != 0)
	*stage = C.int(step)
	return C.int(state)
}

//export MynetUTCStopV2
func MynetUTCStopV2(gen C.ulonglong) { utcRuntime.Stop(uint64(gen)) }
