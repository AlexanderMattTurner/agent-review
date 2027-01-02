import js from "@eslint/js";
import globals from "globals";
import regexp from "eslint-plugin-regexp";

// Lint the JavaScript the template PROPAGATES, under the rules a consumer is likely to point at
// its whole tree (`eslint .`). Deliberately broader than eslint's own recommended set.
export default [
  {
    // `_template/` is the transient template checkout template-sync.sh creates.
    ignores: ["node_modules/", ".venv/", "dist/", "build/", "_template/"],
  },
  js.configs.recommended,
  regexp.configs["flat/recommended"],
  {
    files: ["**/*.js", "**/*.mjs", "**/*.cjs"],
    languageOptions: {
      ecmaVersion: 2024,
      sourceType: "module",
      globals: { ...globals.node },
    },
    rules: {
      "prefer-named-capture-group": "error",
      "prefer-template": "error",
      "no-template-curly-in-string": "error",
      "no-new": "error",
      "no-void": "error",
    },
  },
  {
    // `.js` files here are CommonJS: github-script's `require` loads them, not node's ESM loader.
    files: [".github/scripts/*.js"],
    languageOptions: { sourceType: "commonjs" },
  },
];
