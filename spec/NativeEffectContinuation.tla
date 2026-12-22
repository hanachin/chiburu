---- MODULE NativeEffectContinuation ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* Two calls reuse the same continuation. A zero reply denotes an error.
\* The first success updates a field, the second reads it through an alias.
VARIABLES replies, inputs, call, stage, log, field, completed, expected
vars == <<replies, inputs, call, stage, log, field, completed, expected>>

Init ==
    /\ replies \in [1..2 -> [1..2 -> 0..2]]
    /\ inputs \in [1..2 -> 0..1]
    /\ call = 1 /\ stage = 1 /\ field = inputs[1] /\ log = <<>>
    /\ completed = <<>> /\ expected = <<>>

Update(n, reply) == IF reply = 1 THEN n + 2 ELSE n + 4
Direct(n, pair) ==
    LET saved == Update(n, pair[1])
    IN CASE pair[1] = 0 -> <<"raise", n, <<1>>>>
         [] pair[2] = 0 -> <<"raise", saved, <<1, 2>>>>
         [] OTHER -> <<"return", saved + pair[2], <<1, 2>>>>

Event ==
    /\ call <= 2
    /\ LET reply == replies[call][stage]
           operand == IF Fault = "reuse-reply" THEN replies[1][stage] ELSE reply
           receiver == IF Fault = "reuse-field" THEN inputs[1] ELSE field
           events == Append(log, stage)
           trace == IF Fault = "repeat-effect" THEN Append(events, stage) ELSE events
           delta == IF operand = 1 THEN 2 ELSE (IF Fault = "wrong-arm" THEN 2 ELSE 4)
           applied == IF stage = 1 THEN receiver + delta
                      ELSE (IF Fault = "stale-alias" THEN inputs[call] ELSE field) + operand
       IN IF reply # 0 /\ stage = 1
          THEN /\ field' = applied /\ stage' = 2 /\ log' = trace
               /\ UNCHANGED <<completed, expected, call>>
          ELSE /\ completed' = Append(completed,
                    <<IF reply = 0 THEN "raise" ELSE "return",
                      IF reply = 0 /\ Fault # "publish-on-error" THEN field ELSE applied, trace>>)
               /\ expected' = Append(expected, Direct(inputs[call], replies[call]))
               /\ call' = call + 1 /\ stage' = 1 /\ log' = <<>>
               /\ field' = IF call = 1 THEN inputs[2] ELSE 0
    /\ UNCHANGED <<replies, inputs>>

Next == Event \/ (call = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == completed = expected
EventuallyDone == <>(call = 3)
====
