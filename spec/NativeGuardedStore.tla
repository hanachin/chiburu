---- MODULE NativeGuardedStore ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, field, history, round
vars == <<input, field, history, round>>

Init ==
    /\ input \in [kind : {"string", "array", "wrapper"}, frozen : BOOLEAN,
                  converts : {"same", "different", "raises", "writes-and-raises"}, known : BOOLEAN,
                  override : BOOLEAN, overrideAnswer : BOOLEAN]
    /\ field = <<0, "initial">> /\ history = <<>> /\ round = 1

\* A wrapper reads its body before testing again. An override is observable.
Wraps == IF input.override THEN input.overrideAnswer ELSE input.kind # "array"
ReadTrace == (IF input.kind = "wrapper" THEN <<"body">> ELSE <<>>)
             \o (IF input.override THEN <<"===">> ELSE <<>>)
Arg == IF input.kind = "wrapper" THEN "body-ref" ELSE "argument-ref"
Fails == input.converts \in {"raises", "writes-and-raises"}
FieldOnError(old) == IF input.converts = "writes-and-raises" THEN <<0, "conversion-write">> ELSE old
CallsOnError(calls) == IF input.converts = "writes-and-raises" THEN Append(calls, "conversion-write") ELSE calls
Converted == IF input.converts = "different" THEN "converted-ref" ELSE Arg
Box(n) == <<n, Converted>>
Outcome(status, value, stored, events) ==
    [status |-> status, value |-> value, field |-> stored, events |-> events]

Source(n, old) ==
    LET calls == IF Wraps THEN Append(ReadTrace, "convert") ELSE ReadTrace
        ref == IF Wraps THEN Box(n) ELSE <<0, Arg>>
    IN IF Wraps /\ Fails THEN Outcome("conversion-error", <<0, "none">>, FieldOnError(old), CallsOnError(calls))
       ELSE IF input.frozen THEN Outcome("frozen-error", <<0, "none">>, old, calls)
       ELSE Outcome("return", ref, ref, Append(calls, "write"))

\* Each boundary chooses on its own argument. A native formal can be wider
\* than the actual. An unknown test or user send retains the source path.
Select(known) ==
    IF ~known \/ input.kind = "wrapper" \/ (input.override /\ Fault # "assume-builtin") THEN "source"
    ELSE IF input.kind = "string" THEN "singleton" ELSE "argument"

Apply(arm, n, old) ==
    LET box == arm = "singleton"
        trace == IF box THEN <<"convert">> ELSE <<>>
        ref == IF box THEN Box(IF Fault = "reuse-wrapper" THEN 1 ELSE n)
               ELSE IF Fault = "copy-argument" THEN <<0, "copy">> ELSE <<0, Arg>>
    IN IF arm = "source" THEN Source(n, old)
       ELSE IF box /\ Fails
            THEN Outcome("conversion-error", <<0, "none">>, IF Fault = "early-store" THEN ref ELSE FieldOnError(old), CallsOnError(trace))
       ELSE IF input.frozen THEN Outcome("frozen-error", <<0, "none">>, old, trace)
       ELSE Outcome("return", ref, ref, Append(trace, "write"))

\* The caller may know the arm even when the separately compiled callee
\* did not. Only a normal exit can publish the returned reference as a write.
Publish(arm, result) ==
    LET ref == IF arm = "argument" THEN <<0, Arg>> ELSE result.value
    IN IF arm = "source" THEN result
       ELSE IF result.status # "return" THEN
           IF Fault = "publish-error" THEN [result EXCEPT !.field = ref] ELSE result
       ELSE [result EXCEPT !.value = ref, !.field = ref]

Step ==
    /\ round <= 2
    /\ \E boundary \in {"inline", "native"}, precise \in BOOLEAN :
        LET arm == Select(input.known /\ (boundary = "inline" \/ precise))
            result == Apply(arm, round, field)
            out == IF boundary = "native" THEN Publish(Select(input.known), result) ELSE result
        IN /\ history' = Append(history, out) /\ field' = out.field
    /\ round' = round + 1 /\ UNCHANGED input
Done == round = 3 /\ UNCHANGED vars
Spec == Init /\ [][Step \/ Done]_vars /\ WF_vars(Step)
Parity == /\ Len(history) >= 1 => history[1] = Source(1, <<0, "initial">>)
          /\ Len(history) = 2 => history[2] = Source(2, history[1].field)
EventuallyDone == <>(round = 3)
====
