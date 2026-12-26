--------------------- MODULE SecretBoundaryActualZigBug ---------------------
(* Exact model of `main@b664b26e1` (`managed.zig:1188, 1759, 1810`):
   `SafeRestartSync = FALSE`. Proves TLC finds the real post-timeout
   revoked-secret / stale-rotated-value resurrection bug. *)
EXTENDS SecretBoundary
=============================================================================
