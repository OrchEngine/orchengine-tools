/**
 * What the server does with each new quota snapshot besides telling the TUIs: publish the
 * OpenTelemetry gauges and write the export file, each only when its setting is on, and record
 * the allowance timeline readings (always, locally). None of it asks a provider again. While
 * one publication runs, only the newest snapshot waits.
 */
import {
  buildQuotaExportFromSnapshot,
  resolveExportPath,
  writeQuotaExport,
} from "../lib/quota-export.js";
import {
  configureQuotaTelemetry,
  disposeQuotaTelemetryOwner,
  publishQuotaTelemetry,
} from "../lib/quota-telemetry.js";
import { appendAllowanceReadings } from "./allowance-history.js";
import type { ServerSettings } from "./provider-source.js";
import type { QuotaSnapshot } from "./types.js";

type SnapshotPublisher = {
  publish(snapshot: QuotaSnapshot): void;
  /** Resolves when nothing is waiting or running. */
  idle(): Promise<void>;
  /** Drops the gauges; later snapshots publish nothing. */
  dispose(): void;
};

export function createSnapshotPublisher(params: {
  loadSettings: () => Promise<Pick<ServerSettings, "export" | "telemetry">>;
  log: (message: string, error: unknown) => void;
}): SnapshotPublisher {
  // The telemetry owner: its gauges replace each other and go away with it.
  const owner = {};
  let next: QuotaSnapshot | undefined;
  let running: Promise<void> | undefined;
  let disposed = false;

  async function publishNow(snapshot: QuotaSnapshot): Promise<void> {
    const settings = await params.loadSettings();
    if (disposed) return;
    const token = configureQuotaTelemetry({
      owner,
      enabled: settings.telemetry,
      identity: "quota-snapshot-v6",
    });
    publishQuotaTelemetry(token, snapshot);
    // The allowance timeline samples every new snapshot; unchanged rows append nothing. A
    // sampling failure must not skip the export write below.
    try {
      await appendAllowanceReadings(snapshot);
    } catch (error) {
      params.log("could not record allowance readings", error);
    }
    if (settings.export.enabled) {
      const path = resolveExportPath(settings.export.path);
      await writeQuotaExport(buildQuotaExportFromSnapshot(snapshot), path);
    }
  }

  async function drain(): Promise<void> {
    while (next) {
      const snapshot = next;
      next = undefined;
      try {
        await publishNow(snapshot);
      } catch (error) {
        params.log("could not publish the quota snapshot", error);
      }
    }
    running = undefined;
  }

  return {
    publish(snapshot) {
      if (disposed) return;
      next = snapshot;
      running ??= drain();
    },
    idle: () => running ?? Promise.resolve(),
    dispose() {
      disposed = true;
      next = undefined;
      disposeQuotaTelemetryOwner(owner);
    },
  };
}
