import {encodeTree} from "../json/value-tree.mjs";

const absent = Uint8Array.of(0);

export function createAccessService(identity) {
  const email = identity?.email;
  const available = typeof email === "string" && email.trim() !== "";
  // Keep the public value tree self-contained. A native, typed caller
  // can share its text table with the tree's keys and nested values.
  const getIdentity = () => ({ok: available ? encodeTree(identity) : absent});
  getIdentity.withTextStorage = storage => ({ok: available ? encodeTree(identity, storage) : absent});
  return {"get-identity": getIdentity};
}
