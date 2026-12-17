import { type AllowanceReport } from "./allowance.js";
export declare function allowanceReport(options?: {
    nowMs?: number;
    historyFile?: string;
    plansFile?: string;
}): Promise<AllowanceReport>;
