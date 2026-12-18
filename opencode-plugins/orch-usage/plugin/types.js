// @ts-check
/**
 * JSDoc mirror of `../src/types.zig`: the JSON `orch-usage --json` prints (snake_case) and the
 * RPC shapes built from it. A change in types.zig is made here too; nothing else in this plugin
 * reads a field of these values except to draw it.
 */

/** @typedef {"five_hour" | "daily" | "weekly" | "monthly" | "other"} Window */
/** @typedef {"low" | "medium" | "high"} Confidence */

/**
 * One quota line, display-ready.
 * @typedef {object} Row
 * @property {string} id `<provider_id>.<key>`
 * @property {string} provider_id
 * @property {string | null} [account]
 * @property {string | null} [credential_id]
 * @property {string} [pool] Quota pool inside the provider (`gemini`, `claude_gpt`, ...), "" for the whole quota.
 * @property {string} label
 * @property {Window | null} [window]
 * @property {number | null} [percent_remaining] Percent left, 0..100 (may be below 0).
 * @property {number | null} [resets_at_ms]
 * @property {string} value_text
 * @property {string} [detail_text]
 * @property {boolean} [stale] Last good value served during a provider cooldown (detail_text says so).
 */

/**
 * @typedef {object} ProviderResult
 * @property {string} id
 * @property {string} name
 * @property {boolean} ok
 * @property {string | null} [error_text]
 * @property {Row[]} rows
 */

/**
 * Answer of `orch-usage quota --json`.
 * @typedef {object} Snapshot
 * @property {number} version
 * @property {number} generated_at_ms
 * @property {ProviderResult[]} providers
 */

/**
 * @typedef {object} ModelMultiplier
 * @property {string} provider_id
 * @property {string} model_id
 * @property {number | null} [multiplier]
 * @property {number | null} [relative]
 * @property {number} samples
 * @property {Confidence} confidence
 * @property {number} api_usd
 * @property {string} value_text
 */

/**
 * @typedef {object} AllowancePool
 * @property {string} id
 * @property {string} label
 * @property {number | null} [plan_usd_month]
 * @property {string | null} [baseline_model]
 * @property {ModelMultiplier[]} models
 * @property {number} unattributed_share 0..1, for sorting and meters only
 * @property {string} [unattributed_text] Ready to show, "" when none.
 * @property {string} [summary_text] Ready to show, for example "Plus · $20/mo · baseline gpt-5".
 * @property {string} note
 */

/**
 * Answer of `orch-usage allowance --json`.
 * @typedef {object} AllowanceReport
 * @property {number} version
 * @property {number} generated_at_ms
 * @property {AllowancePool[]} pools
 */

/**
 * One OpenCode login handed to the binary on stdin (`Credential` in types.zig).
 * `value` is OpenCode's resolved login (OAuth tokens, API key, ...), passed through untouched.
 * A login OpenCode could not resolve has `value: { type, resolve_error }` and no secrets.
 * @typedef {object} Credential
 * @property {string} id
 * @property {string} integration_id
 * @property {string} label
 * @property {boolean} active
 * @property {Record<string, unknown>} value
 */

/**
 * What `snapshot` and `refresh` answer, and the data of the `changed` event.
 * `snapshot` is the last good one (null before the first success); `error` is why the last
 * refresh failed (null when it succeeded), short and free of secrets.
 * @typedef {object} UsageState
 * @property {Snapshot | null} snapshot
 * @property {string | null} error
 * @property {boolean} refreshing
 */

/**
 * @typedef {object} AllowanceInput
 * @property {string} [provider]
 * @property {number} [days]
 */

/**
 * @typedef {object} AllowanceOutput
 * @property {AllowanceReport | null} report
 * @property {string | null} error
 */

export {};
