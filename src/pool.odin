package main

import "core:thread"
import "core:sync"
import "core:fmt"
@require import "core:prof/spall"

Pool_TaskProc :: proc(pool: ^Pool, data: rawptr)
Pool_Task :: struct {
	do_work: Pool_TaskProc,
	args: rawptr,
}

Pool :: struct {
	using pool:     thread.Pool,
	spall_backings: ([][]u8 when SELF_TRACE else struct {}),
}

Pool_Adapter :: struct {
	pool: ^Pool,
	task: Pool_Task,
}

pool_task_adapter :: proc(t: thread.Task) {
	a := cast(^Pool_Adapter)t.data
	a.task.do_work(a.pool, a.task.args)
	free(a, t.allocator)
}

pool_thread_init_proc :: proc(t: ^thread.Thread, user_data: rawptr) {
	when SELF_TRACE {
		pool := cast(^Pool)user_data
		backing := make([]u8, spall.BUFFER_DEFAULT_SIZE)
		pool.spall_backings[t.user_index] = backing
		spall_buffer = spall.buffer_create(backing, u32(t.user_index))
	}
}

pool_thread_fini_proc :: proc(t: ^thread.Thread, user_data: rawptr) {
	when SELF_TRACE {
		pool := cast(^Pool)user_data
		spall.buffer_destroy(&spall_ctx, &spall_buffer)
		delete(pool.spall_backings[t.user_index])
	}
}

wait_for_change :: proc(f: ^sync.Futex, expected: u32) {
	for {
		sync.futex_wait(f, expected)
		v := sync.atomic_load(f)
		if u32(v) != expected {
			break
		}
	}
}

pool_add_task :: proc(pool: ^Pool, task: Pool_Task) {
	a := new_clone(Pool_Adapter{pool, task})
	thread.pool_add_task(pool, context.allocator, pool_task_adapter, a)
}

pool_wait :: proc(pool: ^Pool) {
	for thread.pool_num_outstanding(pool) > 0 {
		task, ok := thread.pool_pop_waiting(pool)
		if ok {
			thread.pool_do_work(pool, task)
		} else {
			thread.yield()
		}
	}
}

pool_init :: proc(pool: ^Pool, child_thread_count: int) {
	fmt.printf("Spinning up %d worker threads!\n", child_thread_count)
	when SELF_TRACE {
		pool.spall_backings = make([][]u8, max(child_thread_count, 1))
	}
	thread.pool_init(pool,
		context.allocator,
		child_thread_count,
		pool_thread_init_proc,
		pool,
		pool_thread_fini_proc,
		pool,
	)
	thread.pool_start(pool)
}

pool_destroy :: proc(pool: ^Pool) {
	thread.pool_join(pool)
	thread.pool_destroy(pool)
	when SELF_TRACE {
		delete(pool.spall_backings)
	}
}

Loader_TaskProc :: proc(loader: ^Loader, data: rawptr)
Loader_Task :: struct {
	do_work: Loader_TaskProc,
	args: rawptr,
	cleanup: proc(data: rawptr),
}

Loader :: struct {
	running: bool,

	has_task: sync.Futex,
	done:     sync.Futex,

	task: Loader_Task,
	thread_count: int,
	pool: Pool,

	thrd: ^thread.Thread,
}

_loader_worker :: proc(ptr: rawptr) {
	loader := cast(^Loader)ptr

	when SELF_TRACE {
		buffer_backing := make([]u8, spall.BUFFER_DEFAULT_SIZE)
		spall_buffer = spall.buffer_create(buffer_backing, u32(0xBEEF))
		defer spall.buffer_destroy(&spall_ctx, &spall_buffer)
	}

	pool_init(&loader.pool, loader.thread_count)

	for sync.atomic_load(&loader.running) {
		has_task := sync.atomic_load(&loader.has_task)
		if has_task == 1 {
			loader.task.do_work(loader, loader.task.args)
			loader.task = Loader_Task{}
			sync.atomic_store(&loader.has_task, 0)
			sync.futex_signal(&loader.has_task)
		}

		if !sync.atomic_load(&loader.running) { break }
		wait_for_change(&loader.has_task, 0)
	}

	// A task may be published while the loader is waiting. Shutdown owns the
	// task slot after the worker observes running == false; reclaim it before
	// tearing down the pool so its state cannot outlive the loader.
	if sync.atomic_load(&loader.has_task) == 1 {
		task := loader.task
		sync.atomic_store(&loader.has_task, 0)
		if task.cleanup != nil {
			task.cleanup(task.args)
		}
		loader.task = Loader_Task{}
	}

	pool_wait(&loader.pool)
	pool_destroy(&loader.pool)

	sync.atomic_store(&loader.done, 1)
	sync.futex_signal(&loader.done)
}

loader_init :: proc(loader: ^Loader, thread_count: int) {
	loader^ = Loader{
		running      = true,
		done         = 0,
		thread_count = thread_count,
	}
	loader.thrd = thread.create_and_start_with_data(loader, _loader_worker)
}

loader_set_task :: proc(loader: ^Loader, task: Loader_Task) {
	loader.task = task
	sync.atomic_store(&loader.has_task, 1)
	sync.futex_signal(&loader.has_task)
}

loader_discard_pending_task :: proc(loader: ^Loader) {
	if sync.atomic_load(&loader.has_task) != 1 {
		return
	}

	task := loader.task
	sync.atomic_store(&loader.has_task, 0)
	if task.cleanup != nil {
		task.cleanup(task.args)
	}
	loader.task = Loader_Task{}
}

loader_wait :: proc(loader: ^Loader) {
	wait_for_change(&loader.has_task, 1)
}

loader_destroy :: proc(loader: ^Loader) {
	if loader.thrd == nil {
		loader_discard_pending_task(loader)
		return
	}

	sync.atomic_store(&loader.running, false)
	sync.atomic_store(&loader.has_task, 1)
	sync.futex_signal(&loader.has_task)

	done := sync.atomic_load(&loader.done)
	if done == 0 {
		wait_for_change(&loader.done, 0)
	}

	thread.join(loader.thrd)
	thread.destroy(loader.thrd)
	loader.thrd = nil
	loader_discard_pending_task(loader)
}
