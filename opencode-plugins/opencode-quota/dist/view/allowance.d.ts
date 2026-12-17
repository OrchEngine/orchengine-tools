/**
 * The allowance report as plain text lines: one section per subscription pool, its models
 * cheapest first by observed multiplier (subscription dollars per API dollar), with the sample
 * count and any detected price change. The CLI prints this; the GUI lays the same fields out
 * as a table.
 */
import type { AllowanceReport } from "../core/allowance.js";
export declare function allowanceText(report: AllowanceReport): string;
