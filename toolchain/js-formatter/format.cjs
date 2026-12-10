"use strict";

function transform(source, filename, plugin, options = {}) {
  let babel;
  try {
    babel = require("@babel/core");
  } catch (error) {
    if (error.code !== "MODULE_NOT_FOUND") throw error;
    throw new Error("Install the JS build dependencies with pnpm install --frozen-lockfile", {cause: error});
  }
  return babel.transformSync(source, {
    filename,
    sourceType: "module",
    configFile: false,
    babelrc: false,
    browserslistConfigFile: false,
    sourceMaps: false,
    plugins: [[require(plugin), options]],
  }).code + "\n";
}

module.exports = {transform};
