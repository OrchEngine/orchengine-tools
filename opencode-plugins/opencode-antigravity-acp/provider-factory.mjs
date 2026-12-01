// Placeholder module for OpenCode's DynamicProviderPlugin. It only exists so the core
// dynamic AISDK hook does not try to install `@opencode/antigravity` from npm. The
// real SDK is installed by this plugin's `sdk` hook, which runs after this one.
export const createAntigravity = () => ({
  languageModel: () => {
    throw new Error("Antigravity models are provided by the antigravity plugin hook")
  },
})
