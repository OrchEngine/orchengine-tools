/**
 * The allowance report as plain text lines: one section per subscription pool, its models
 * cheapest first by observed multiplier (subscription dollars per API dollar), with the sample
 * count and any detected price change. The CLI prints this; the GUI lays the same fields out
 * as a table.
 */
import type { AllowanceModelRow, AllowanceReport } from "../core/allowance.js";
import { formatShare, formatTokens, formatUsd } from "./format.js";

function multiplierText(row: AllowanceModelRow): string {
  if (row.multiplier !== undefined) return `${row.multiplier.toFixed(3)}x`;
  if (row.anchorPercentPerApiUsd !== undefined) {
    return `${row.anchorPercentPerApiUsd.toFixed(3)}%-pts/$1`;
  }
  return "—";
}

function relativeText(row: AllowanceModelRow): string {
  return row.relativeMultiplier !== undefined ? `${row.relativeMultiplier.toFixed(2)}x` : "—";
}

function changeValue(change: NonNullable<AllowanceModelRow["change"]>, value: number): string {
  return change.unit === "multiplier" ? `${value.toFixed(3)}x` : `${value.toFixed(3)}%-pts/$1`;
}

function changeText(row: AllowanceModelRow): string {
  if (!row.change) return "";
  const direction = row.change.direction === "up" ? "price up" : "price down";
  return ` (${direction} ${changeValue(row.change, row.change.from)} → ${changeValue(row.change, row.change.to)})`;
}

export function allowanceText(report: AllowanceReport): string {
  const lines: string[] = ["Allowance: subscription cost per API dollar, by model", ""];
  if (report.pools.length === 0) {
    lines.push("No subscription pools in the recorded history yet.", "");
  }
  for (const pool of report.pools) {
    const plan = pool.planPriceUsd !== undefined ? ` (${formatUsd(pool.planPriceUsd)}/mo plan)` : "";
    const anchor = pool.anchorWindow ? ` · anchored on ${pool.anchorWindow}` : "";
    lines.push(`## ${pool.label}${plan}${anchor}`);
    if (pool.unattributedShare !== undefined) {
      lines.push(
        `${formatShare(pool.unattributedShare)} of this pool's use is not attributed to local tokens.`,
      );
    }
    lines.push(
      "| Model | Multiplier | vs baseline | Samples | Anchor tokens |",
      "| --- | ---: | ---: | ---: | ---: |",
    );
    for (const row of pool.models) {
      lines.push(
        `| ${row.providerID}/${row.modelID} | ${multiplierText(row)} | ${relativeText(row)} | ${row.observations} | ${formatTokens(row.tokens)}${changeText(row)} |`,
      );
    }
    lines.push(
      "",
      `${pool.cleanIntervals} clean interval(s) of ${pool.intervals}; lower multiplier = cheaper per API dollar.`,
      "",
    );
  }
  for (const note of report.notes) lines.push(`_${note}_`, "");
  return `${lines.join("\n").trimEnd()}\n`;
}
