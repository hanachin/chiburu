---- MODULE NativeRegexpDotstar ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES bytes, prefix, dotAll, finalNewline, checkedPrefix, at, done, span
Vars == <<bytes, prefix, dotAll, finalNewline, checkedPrefix, at, done, span>>
Init ==
  /\ bytes \in UNION {[1..n -> {10, 97, 255}] : n \in 0..5}
  /\ prefix \in UNION {[1..n -> {10, 97}] : n \in 0..2}
  /\ dotAll \in BOOLEAN
  /\ finalNewline \in BOOLEAN
  /\ checkedPrefix = FALSE
  /\ at = 0
  /\ done = FALSE
  /\ span = <<>>
PrefixMatches ==
  /\ Len(prefix) <= Len(bytes)
  /\ \A i \in 1..Len(prefix): prefix[i] = bytes[i]
CheckPrefix ==
  /\ ~checkedPrefix
  /\ checkedPrefix' = TRUE
  /\ UNCHANGED <<bytes, prefix, dotAll, finalNewline, span>>
  /\ IF PrefixMatches \/ (Fault = "ignore-prefix" /\ Len(prefix) <= Len(bytes))
     THEN /\ at' = IF Fault = "scan-prefix" THEN 0 ELSE Len(prefix)
          /\ done' = FALSE
     ELSE /\ done' = TRUE /\ UNCHANGED at
Scan ==
  /\ checkedPrefix
  /\ ~done
  /\ UNCHANGED <<bytes, prefix, dotAll, finalNewline, checkedPrefix>>
  /\ IF dotAll /\ Fault # "ignore-dotall"
     THEN /\ done' = TRUE
          /\ span' = <<0, Len(bytes)>>
          /\ UNCHANGED at
     ELSE IF at = Len(bytes)
          THEN /\ done' = TRUE /\ span' = <<0, at>> /\ UNCHANGED at
          ELSE IF bytes[at+1] = 10
               THEN /\ done' = TRUE /\ UNCHANGED at
                    /\ span' = IF finalNewline /\ (at+1 = Len(bytes) \/ Fault = "accept-lines")
                               THEN <<0, IF Fault = "consume-newline" THEN at+1 ELSE at>>
                               ELSE <<>>
               ELSE /\ at' = at+1 /\ UNCHANGED <<done, span>>
Advance == CheckPrefix \/ Scan
Spec == Init /\ [][Advance \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Advance)
Newlines == {i \in (Len(prefix)+1)..Len(bytes) : bytes[i] = 10}
StartsWith ==
  IF Len(prefix) = 0 THEN TRUE
  ELSE IF Len(bytes) < Len(prefix) THEN FALSE
  ELSE SubSeq(bytes, 1, Len(prefix)) = prefix
Expected ==
  IF ~StartsWith THEN <<>>
  ELSE IF dotAll \/ Newlines = {} THEN <<0, Len(bytes)>>
  ELSE IF finalNewline /\ Newlines = {Len(bytes)} THEN <<0, Len(bytes)-1>>
  ELSE <<>>
Parity == done => span = Expected
EventuallyDone == <>done
====
