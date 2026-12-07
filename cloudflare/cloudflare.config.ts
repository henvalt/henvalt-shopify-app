import { defineConfig } from "cf/config";
import * as entrypoint from "./mailersend-egress-worker.js" with { type: "cf-worker" };

export default defineConfig({
  worker: {
    name: "henvalt-mailersend-egress-session-lock",
    entrypoint,
    compatibilityDate: "2026-12-07",
    compatibilityFlags: ["nodejs_compat"],
    workersDev: true,
    observability: {
      enabled: true,
      traces: { enabled: true },
    },
  },
});
