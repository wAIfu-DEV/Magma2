mod compiler_runtime

use "std:cpu" cpu
use "std:thread_pool" thread_pool
use "std:executor" executor

pub initializeThreadPool(threadCnt u64) !$thread_pool.ThreadPool:
    cores := cpu.coreCount()
    if threadCnt != 0:
        cores = threadCnt
    ..
    scheduler := executor.singleThread()
    pool thread_pool.ThreadPool
    if cores > 1:
        pool = try thread_pool.new(ctx.alloc, 1, cores, 512, 1)
        scheduler = pool.executor()
    else:
        pool = thread_pool.ThreadPool(state=none)
    ..
    ctx.exec = scheduler
    ret move pool
..

