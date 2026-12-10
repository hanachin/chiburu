---- MODULE NativeRegexpBorrow ----
EXTENDS Sequences
CONSTANT Fault
VARIABLES input, subject, events, output
Vars == <<input, subject, events, output>>
Inputs == [encoding: {"UTF-8", "US-ASCII"}, bytes: {"ASCII", "non-ASCII", "invalid"},
           metadata: {"ok", "error"}, search: {"match", "miss", "error"}]
Valid(i) == i.bytes = "ASCII" \/ (i.encoding = "UTF-8" /\ i.bytes = "non-ASCII")
Expected(i) ==
    IF i.metadata = "error" THEN "metadata error"
    ELSE IF ~Valid(i) THEN i.encoding
    ELSE i.search
ExpectedCalls(i) == IF i.metadata = "error" \/ ~Valid(i)
                    THEN <<"metadata">> ELSE <<"metadata", "search">>
Init ==
    /\ input \in Inputs /\ subject = input.bytes
    /\ events = <<>> /\ output = "pending"
Read ==
    /\ output = "pending"
    /\ subject' = IF Fault = "mutate-argument" THEN "changed" ELSE subject
    /\ events' = IF Fault = "omit-metadata" THEN <<"search">> ELSE ExpectedCalls(input)
    /\ output' = IF Fault = "assume-utf8"
                 THEN Expected([input EXCEPT !.encoding = "UTF-8"]) ELSE Expected(input)
    /\ UNCHANGED input
Done == /\ output # "pending" /\ UNCHANGED Vars
Spec == Init /\ [][Read \/ Done]_Vars /\ WF_Vars(Read)
Parity == output = "pending" \/
          (subject = input.bytes /\ output = Expected(input) /\ events = ExpectedCalls(input))
EventuallyDone == <>(output # "pending")
====
