// Shim of apps/web/src/components/settings/accounts/ProviderSignInDialog.tsx.
//
// Synara signs a provider account in by running the CLI's login in a terminal drawn in this
// dialog (xterm). The chat page has no terminal and the app serves no sign-in RPC: a CLI is
// signed in from Cascade's own terminal. The dialog closes as soon as it opens. Same export.
import type { ProviderKind } from "@synara/contracts";
import { useEffect } from "react";

export default function ProviderSignInDialog(props: {
  provider: ProviderKind;
  instanceId: string;
  accountLabel: string;
  closeWhenAuthenticated?: boolean;
  onClose: () => void;
}) {
  const { onClose } = props;
  useEffect(() => {
    onClose();
  }, [onClose]);
  return null;
}
