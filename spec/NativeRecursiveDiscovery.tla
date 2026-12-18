---- MODULE NativeRecursiveDiscovery ----
EXTENDS Naturals, FiniteSets
CONSTANT Fault, RestartOnDiscovery
VARIABLES needed, known, before, bodies, remaining, restarts, visits, phase
Vars == <<needed, known, before, bodies, remaining, restarts, visits, phase>>

Methods == 1..3
Init == /\ needed \in SUBSET Methods /\ known = {} /\ before = {}
        /\ bodies = {} /\ remaining = needed /\ restarts = 0 /\ visits = 0 /\ phase = "pass"

\* A successful body is provisional until the same boundary facts have
\* been used at earlier call sites in a complete pass.
Visit(method) ==
    /\ phase = "pass" /\ method \in remaining
    /\ visits' = visits + (IF Fault = "repeat-visit" THEN 2 ELSE 1)
    /\ known' = known \cup {method}
    /\ IF method \notin known /\ (RestartOnDiscovery \/ Fault = "eager-restart")
       THEN /\ before' = known' /\ bodies' = {} /\ remaining' = needed
            /\ restarts' = restarts + 1
       ELSE /\ bodies' = bodies \cup {method} /\ remaining' = remaining \ {method}
            /\ UNCHANGED <<before, restarts>>
    /\ UNCHANGED <<needed, phase>>

Finish ==
    /\ phase = "pass" /\ remaining = {}
    /\ IF before = known \/ Fault = "publish-dirty"
       THEN /\ phase' = "done" /\ UNCHANGED <<before, bodies, remaining, restarts>>
       ELSE /\ phase' = "pass" /\ before' = known /\ remaining' = needed
            /\ bodies' = IF Fault = "reuse-provisional" THEN bodies ELSE {}
            /\ restarts' = restarts + 1
    /\ UNCHANGED <<needed, known, visits>>

Next == (\E method \in Methods : Visit(method)) \/ Finish
        \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
EventuallyDone == <>(phase = "done")

Proofs == /\ bodies = needed \ remaining
          /\ (phase = "done" => /\ known = needed /\ before = known)
RestartBound == restarts <= (IF RestartOnDiscovery THEN Cardinality(needed) ELSE 1)
\* For the same set of n reachable boundaries, restarting at each
\* discovery takes n discovery visits and at least n validation visits,
\* even if a fresh method is chosen first on every restart.
BatchWork ==
    ~RestartOnDiscovery =>
        /\ restarts <= Cardinality(needed)
        /\ visits <= 2 * Cardinality(needed)
====
