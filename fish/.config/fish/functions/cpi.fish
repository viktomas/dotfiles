# cpi — "clean pi": a pi session detached from the current task's memory.
#
# Blanking TASK_ID disables the *task* duties: the task extension injects
# no task context, no agent status is written back to the task file, and
# the session doesn't treat the task's state file as its own. Use it for
# throwaway questions inside a task's zellij session, where a second agent
# rewriting the state file would corrupt the task's memory.
#
# Attention duties still apply by design: the session still ends messages
# with the GATE/DONE marker and still gets queued for `task next` /
# `task fleet`, keyed by its own zellij session instead of the host task.
# Set PI_PROGRAM_STATUS=0 instead if you need those fully off.
function cpi
    TASK_ID="" pi $argv
end
