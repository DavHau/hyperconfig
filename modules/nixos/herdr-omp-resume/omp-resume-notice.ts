// omp-resume-notice: hands omp-resume's restart notice to a resumed session.
//
// ./omp_resume.py starts an interrupted session either with `omp --restore`
// (only when everything it would re-run is read-only: it goes on with the
// interrupted turn and revives the interrupted subagents; it takes no prompt)
// or with `omp --resume` (nothing re-runs by itself). Either way it passes the
// notice in OMP_RESUME_NOTICE and this file with `--hook`. The variable is
// removed at once (no tool's shell and no subagent inherits it). Once the
// root session has started and a restore had its moment (SETTLE_MS), the
// notice goes in: as the next prompt when the session is idle (`--resume`, or
// nothing was restorable), else queued as a follow-up after the restored turn.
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
      const idle = ctx?.isIdle?.() !== false;
      Promise.resolve(pi.sendUserMessage(notice, idle ? undefined : { deliverAs: "followUp" })).catch((err) => {
        console.error(`omp-resume-notice: ${err}`);
      });
    }, SETTLE_MS);
    timer.unref?.();
  });
}
