--------------------- MODULE SecretBoundaryMutantLeak ---------------------
(* Negative mutant disabling host-scope checking and inbound reflection
   redaction (`EnforceHostScope = FALSE`, `EnforceInboundRedact = FALSE`),
   proving `NoSubstitutionToUnauthorizedHost`, `NoCrossHostRedirectLeak`,
   `NoRawSecretInGuestView`, and `FailClosedOnBoundaryError` actively fire. *)
EXTENDS SecretBoundary
=============================================================================
