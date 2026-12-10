import {encodeTree} from "../json/value-tree.mjs";

const absent = Uint8Array.of(0);

export function createAccessService(identity) {
  const email = identity?.email;
  const available = typeof email === "string" && email.trim() !== "";
  return {
    "get-identity": () => ({ok: available ? encodeTree(identity) : absent}),
  };
}
