#!/usr/bin/env node
// @ts-check
// An ACP target that never answers, used to prove the startup timeout fires.

import { createInterface } from "node:readline";

const input = createInterface({ input: process.stdin });
input.on("line", (line) => {
  void line;
});