export function approveCompanionBootstrap(request) {
  if (request.kind === "extension-management" || request.kind === "extension-permission-access") {
    return { kind: "approve-once", approvedInteractively: true };
  }
  return { kind: "no-result" };
}
