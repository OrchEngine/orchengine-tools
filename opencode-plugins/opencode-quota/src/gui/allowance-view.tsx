/** @jsxImportSource solid-js */
/**
 * The usage window's Allowance view: for each subscription pool, its models cheapest first by
 * observed multiplier (plan dollars burned per API-priced dollar), against the pool baseline,
 * with the sample count behind each number, any detected price change, and the share of the
 * pool's burn no local token explains. The numbers come from the server's allowance report.
 */
import type { Context } from "@opencode/plugin/gui";
import { For, Show } from "solid-js";
import type { AllowanceModelRow, AllowanceReport } from "../core/allowance.js";
import { formatShare, formatTokens, formatUsd } from "../view/format.js";

type AllowanceProps = {
  ctx: Context;
  report: AllowanceReport;
  providerId?: string;
};

function multiplierText(row: AllowanceModelRow): string {
  if (row.multiplier !== undefined) return `${row.multiplier.toFixed(3)}x`;
  if (row.anchorPercentPerApiUsd !== undefined) {
    return `${row.anchorPercentPerApiUsd.toFixed(3)}%/$1`;
  }
  return "—";
}

export function AllowanceView(props: AllowanceProps) {
  const { ctx } = props;
  const pools = () =>
    props.report.pools.filter(
      (pool) => props.providerId === undefined || pool.providerId === props.providerId,
    );
  return (
    <>
      <Show
        when={pools().length > 0}
        fallback={<p class="oq-note">{ctx.t("allowance.empty")}</p>}
      >
      <For each={pools()}>
        {(pool) => (
          <div>
            <div class="oq-section">
              {pool.label}
              {pool.planPriceUsd !== undefined
                ? ` · ${ctx.t("allowance.plan", { price: formatUsd(pool.planPriceUsd) })}`
                : ""}
            </div>
            <Show when={pool.unattributedShare !== undefined}>
              <p class="oq-note">
                {ctx.t("allowance.unattributed", {
                  share: formatShare(pool.unattributedShare ?? 0),
                })}
              </p>
            </Show>
            <table class="oq-table">
              <thead>
                <tr>
                  <th>{ctx.t("allowance.model")}</th>
                  <th>{ctx.t("allowance.multiplier")}</th>
                  <th>{ctx.t("allowance.relative")}</th>
                  <th>{ctx.t("allowance.samples")}</th>
                  <th>{ctx.t("allowance.tokens")}</th>
                </tr>
              </thead>
              <tbody>
                <For each={pool.models}>
                  {(row) => (
                    <tr>
                      <td>
                        {row.providerID}/{row.modelID}
                        <Show when={row.change}>
                          {(change) => (
                            <> ({ctx.t(`allowance.change.${change().direction}`, {
                              from:
                                change().unit === "multiplier"
                                  ? `${change().from.toFixed(3)}x`
                                  : `${change().from.toFixed(3)}%/$1`,
                              to:
                                change().unit === "multiplier"
                                  ? `${change().to.toFixed(3)}x`
                                  : `${change().to.toFixed(3)}%/$1`,
                            })})</>
                          )}
                        </Show>
                      </td>
                      <td>{multiplierText(row)}</td>
                      <td>
                        {row.relativeMultiplier !== undefined
                          ? `${row.relativeMultiplier.toFixed(2)}x`
                          : "—"}
                      </td>
                      <td>{row.observations}</td>
                      <td>{formatTokens(row.tokens)}</td>
                    </tr>
                  )}
                </For>
              </tbody>
            </table>
          </div>
        )}
      </For>
      </Show>
      <For each={props.report.notes}>{(note) => <p class="oq-note">{note}</p>}</For>
    </>
  );
}
