---- MODULE NativeStringBoundary ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES mode, bytes, tag, outcome, phase
Vars == <<mode, bytes, tag, outcome, phase>>

Modes == {"UTF-8", "US-ASCII", "ASCII-8BIT"}
Bytes == {"ascii", "utf8", "invalid-utf8"}
Valid(encoding, text) ==
    CASE encoding = "UTF-8" -> text # "invalid-utf8"
      [] encoding = "US-ASCII" -> text = "ascii"
      [] OTHER -> TRUE
Search(encoding, text) ==
    IF Valid(encoding, text)
    THEN IF text = "ascii" THEN "match" ELSE "no-match"
    ELSE encoding

Init ==
    /\ mode \in Modes /\ bytes \in Bytes
    /\ tag = "pending" /\ outcome = "pending" /\ phase = "return"
Return ==
    /\ phase = "return"
    /\ tag' = IF Fault = "erase-tag" THEN "UTF-8" ELSE mode
    /\ phase' = "search"
    /\ UNCHANGED <<mode, bytes, outcome>>
Observe ==
    /\ phase = "search"
    /\ outcome' =
        IF Fault = "skip-validation" THEN IF bytes = "ascii" THEN "match" ELSE "no-match"
        ELSE Search(IF Fault = "assume-utf8" THEN "UTF-8" ELSE tag, bytes)
    /\ phase' = "done"
    /\ UNCHANGED <<mode, bytes, tag>>
Next == Return \/ Observe \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (phase # "return" => tag = mode)
          /\ (phase = "done" => outcome = Search(mode, bytes))
EventuallyDone == <>(phase = "done")
====
