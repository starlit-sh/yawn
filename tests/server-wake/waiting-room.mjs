// Stands in for the part of the worker that waits for a Mac's answer. See `press` in relay/src/worker.js.
export function waitingRoom(limit = 20_000, gap = 5_000) {
  const all = new Set();
  return {
    waiting: () => [...all],
    hold: (request) => new Promise((done) => {
      let timer;
      const end = (status, body) => { clearTimeout(timer); all.delete(one); done({ status, body }); };
      const wait = (ms, status, body) => { clearTimeout(timer); timer = setTimeout(end, ms, status, body); };
      const one = {
        ...request, answer: (body) => end(body.ok ? 200 : body.error === "rate_limited" ? 429 : 403, body),
        sent(message, t) { delete one.early; Object.assign(one, { message, t }); wait(limit, 504, { ok: false, error: "mac_timeout", t }); },
      };
      if (request.early) wait(gap, 503, request.away); else wait(limit, 504, { ok: false, error: "mac_timeout", t: request.t });
      all.add(one);
    }),
  };
}
