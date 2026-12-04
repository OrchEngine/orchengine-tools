export * as AntigravityQuestions from "./question-bridge.js"

import type { CreateElicitationRequest } from "@agentclientprotocol/sdk"

/** One entry of OpenCode's `question` tool, in the shape its input schema accepts. */
export interface Question {
  readonly question: string
  readonly header: string
  readonly options: ReadonlyArray<{ readonly label: string; readonly description: string }>
  readonly multiple?: boolean
}

/** The content of an accepted elicitation, keyed by the agent's schema properties. */
export type Content = Record<string, string | string[]>

export interface Bridge {
  readonly questions: readonly Question[]
  /**
   * Maps one answer list per question back to the elicitation content. Returns `undefined` when
   * nothing was answered, so the caller can cancel instead of accepting an empty payload.
   */
  readonly respond: (answers: ReadonlyArray<readonly string[] | undefined>) => Content | undefined
}

interface Choice {
  readonly label: string
  readonly value: string
}

interface QuestionPlan {
  readonly choiceKey?: string
  readonly textKey?: string
  readonly question: string
  readonly choices: readonly Choice[]
  readonly multiple: boolean
}

/** agy names choices `qN` and typed answers `qN_other`; numbering starts at 1 and may skip. */
const QUESTION_KEY = /^q(\d+)(_other)?$/

function asRecord(value: unknown): Record<string, unknown> | undefined {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : undefined
}

function nonEmpty(value: unknown): string | undefined {
  return typeof value === "string" && value.trim().length > 0 ? value.trim() : undefined
}

function readChoices(schema: Record<string, unknown> | undefined): Choice[] | undefined {
  const variants = Array.isArray(schema?.oneOf)
    ? schema.oneOf
    : Array.isArray(schema?.anyOf)
      ? schema.anyOf
      : undefined
  if (!variants || variants.length === 0) return undefined
  // Labels are the answer identity OpenCode returns, so they must stay unique.
  const seen = new Set<string>()
  const choices: Choice[] = []
  for (const variant of variants) {
    const record = asRecord(variant)
    const value = record?.const
    if (typeof value !== "string") return undefined
    const base = nonEmpty(record?.title) ?? value
    let label = base
    for (let n = 2; seen.has(label); n += 1) label = `${base} (${n})`
    seen.add(label)
    choices.push({ label, value })
  }
  return choices
}

function planQuestion(n: number, choice?: Record<string, unknown>, other?: Record<string, unknown>): QuestionPlan | undefined {
  const textKey = other?.type === "string" ? `q${n}_other` : undefined
  if (!choice) {
    return textKey
      ? { question: nonEmpty(other!.title) ?? textKey, textKey, choices: [], multiple: false }
      : undefined
  }
  const multiple = choice.type === "array"
  if (!multiple && choice.type !== "string") return undefined
  const choices = readChoices(multiple ? asRecord(choice.items) : choice)
  if (!choices) return undefined
  return {
    question: nonEmpty(choice.title) ?? `q${n}`,
    choiceKey: `q${n}`,
    ...(textKey === undefined ? {} : { textKey }),
    choices,
    multiple,
  }
}

/**
 * Converts the form `agy acp` sends for `ask_question` into OpenCode questions. Returns `undefined`
 * for any other form, which the caller declines instead of guessing an answer.
 */
export function fromElicitation(request: CreateElicitationRequest): Bridge | undefined {
  if (request.mode !== "form") return undefined
  const properties = asRecord(asRecord(request.requestedSchema)?.properties)
  if (!properties) return undefined

  const fields = new Map<number, { choice?: Record<string, unknown>; other?: Record<string, unknown> }>()
  for (const [key, value] of Object.entries(properties)) {
    const match = QUESTION_KEY.exec(key)
    const field = asRecord(value)
    // Ignore unrelated metadata fields instead of declining the whole form.
    if (!match || !field) continue
    const entry = fields.get(Number(match[1])) ?? {}
    if (match[2]) entry.other = field
    else entry.choice = field
    fields.set(Number(match[1]), entry)
  }

  // agy serializes `q10` before `q2`; restore numeric order.
  const plans: QuestionPlan[] = []
  for (const [n, { choice, other }] of [...fields].sort(([a], [b]) => a - b)) {
    const plan = planQuestion(n, choice, other)
    if (!plan) return undefined
    plans.push(plan)
  }
  if (plans.length === 0) return undefined

  return {
    questions: plans.map((plan, index) => ({
      header: plans.length > 1 ? `Question ${index + 1}` : "Question",
      question: plan.question,
      options: plan.choices.map((choice) => ({ label: choice.label, description: "" })),
      ...(plan.multiple ? { multiple: true } : {}),
    })),
    respond: (answers) => {
      const content: Content = {}
      let answered = false
      plans.forEach((plan, index) => {
        const values: string[] = []
        const typed: string[] = []
        for (const entry of answers[index] ?? []) {
          const choice = plan.choices.find((candidate) => candidate.label === entry)
          if (choice) values.push(choice.value)
          else if (entry.trim().length > 0) typed.push(entry)
        }
        if (plan.choiceKey && values.length > 0) {
          content[plan.choiceKey] = plan.multiple ? values : values[0]
          answered = true
        }
        if (plan.textKey && typed.length > 0) {
          content[plan.textKey] = typed.join(", ")
          answered = true
        }
      })
      // Nothing answered (dismissed or empty form): cancel, don't accept {}.
      return answered ? content : undefined
    },
  }
}
