// @ts-check
/**
 * Pure drawing helpers of the TUI part: they turn RPC results into dialog options. They import
 * nothing from OpenCode, so tests load them without a TUI runtime.
 */

/** @typedef {import("./types.js").UsageState} UsageState */
/** @typedef {import("./types.js").AllowancePool} AllowancePool */

const METER_CELLS = 10;
export const REFRESH = "orch-usage:refresh";

/**
 * A ten-cell bar for a percent left, "" when there is none.
 * @param {number | null | undefined} percent
 */
export function meter(percent) {
  if (typeof percent !== "number" || !Number.isFinite(percent)) return "";
  const filled = Math.round((Math.min(100, Math.max(0, percent)) / 100) * METER_CELLS);
  return "▰".repeat(filled) + "▱".repeat(METER_CELLS - filled);
}

/**
 * The quota dialog's options, one per row, grouped by provider.
 * @param {UsageState} state
 */
export function quotaOptions(state) {
  /** @type {Array<{ title: string, value: string, description?: string, footer?: string, category?: string }>} */
  const options = [];
  if (state.error) {
    options.push({
      title: "Last refresh failed",
      value: "orch-usage:error",
      description: state.error,
      category: "Status",
    });
  }
  for (const provider of state.snapshot?.providers ?? []) {
    if (!provider.ok) {
      options.push({
        title: provider.name,
        value: `${provider.id}:error`,
        description: provider.error_text ?? "failed",
        category: provider.name,
      });
    }
    for (const row of provider.rows) {
      const title = row.account ? `${row.account} ${row.label}` : row.label;
      const description = [meter(row.percent_remaining), row.detail_text]
        .filter((part) => part)
        .join("  ");
      options.push({
        title,
        value: row.id,
        description: description || undefined,
        footer: row.value_text,
        category: provider.name,
      });
    }
  }
  options.push({ title: "Refresh now", value: REFRESH, category: "Actions" });
  return options;
}

/**
 * The allowance dialog's options, one per pool.
 * @param {AllowancePool[]} pools
 */
export function poolOptions(pools) {
  return pools.map((pool) => ({
    title: pool.label,
    value: pool.id,
    description:
      [pool.summary_text, pool.unattributed_text, pool.note].filter((part) => part).join(" · ") || undefined,
    footer: `${pool.models.length} model${pool.models.length === 1 ? "" : "s"}`,
  }));
}

/**
 * The model options of one pool.
 * @param {AllowancePool} pool
 */
export function modelOptions(pool) {
  return pool.models.map((model) => ({
    title: model.model_id,
    value: `${model.provider_id}/${model.model_id}`,
    description: `${model.confidence} confidence, ${model.samples} samples`,
    footer: model.value_text,
    category: model.provider_id,
  }));
}

