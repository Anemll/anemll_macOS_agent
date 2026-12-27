// Installed in Pi's global extensions directory. Share the tool implementation
// with the optional launcher, but leave normal Pi's editor and chat alone.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { registerMacUI } from "../skills/anemll-macos-agent/ui.ts";

export default function (pi: ExtensionAPI) {
  registerMacUI(pi, false);
}
