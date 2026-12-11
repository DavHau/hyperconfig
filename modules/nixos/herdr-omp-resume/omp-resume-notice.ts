// omp-resume-notice: hands omp-resume's restart notice to a resumed session,
// as a prompt: the session goes on working.
//
// ./omp_resume.py starts a session that was busy at a restart either with
// `omp --restore` (only when everything it would re-run is read-only: it goes
// on with the interrupted turn and revives the interrupted subagents; it takes
// no prompt) or with `omp --resume` (nothing re-runs by itself). Either way it
// passes the notice in OMP_RESUME_NOTICE and this file with `--hook` (idle
// sessions get neither). The variable is removed at once (no tool's shell and
// no subagent inherits it). Once the root session has started and a restore
// had its moment (SETTLE_MS), the notice goes in through sendUserMessage: when
// the session is idle (`--resume`, or nothing was restorable) that is
// AgentSession.prompt, a new model turn at once; else it is queued as a
// follow-up and starts the next turn when the restored one ends.
// @ts-nocheck

const notice = process.env.OMP_RESUME_NOTICE;
delete process.env.OMP_RESUME_NOTICE;
const SETTLE_MS = 3000;
let armed = false;

export default function (pi) {
  if (!notice) return;
  pi.on("session_start", (_event, ctx) => {
    if (armed || ctx?.hasUI !== true) return;
    armed = true;
    const timer = setTimeout(() => {
      // (without isIdle a running restored turn gets the notice as a steer
      // instead of a follow-up: it still reaches the model)
      const idle = ctx?.isIdle?.() !== false;
      Promise.resolve(pi.sendUserMessage(notice, idle ? undefined : { deliverAs: "followUp" })).catch((err) => {
        console.error(`omp-resume-notice: ${err}`);
      });
    }, SETTLE_MS);
    timer.unref?.();
  });
}
