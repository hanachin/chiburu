---- MODULE NativeStringFacts ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES raw, enc, needle, needleEnc, phase, snapshot, derived
Vars == <<raw,enc,needle,needleEnc,phase,snapshot,derived>>
Texts == {<<>>, <<65>>, <<65,66>>, <<128>>, <<128,65>>}
Ascii(s) == \A i \in 1..Len(s) : s[i] < 128
Equal(s,t,a,b) == s = t /\ (a = b \/ Ascii(s))
Prefix(s,t) == Len(t) <= Len(s) /\ \A i \in 1..Len(t) : s[i] = t[i]
Init == /\ raw \in Texts \cup {<<256>>} /\ needle \in Texts
        /\ enc \in {"utf8","binary"} /\ needleEnc \in {"utf8","binary"}
        /\ phase = "compare" /\ snapshot = FALSE /\ derived = <<>>
Actual == IF raw = <<256>> THEN FALSE ELSE Equal(raw,needle,enc,needleEnc)
Compare == /\ phase = "compare" /\ phase' = "transform"
           /\ snapshot' = IF Fault = "ignore-encoding" THEN raw = needle ELSE Actual
           /\ UNCHANGED <<raw,enc,needle,needleEnc,derived>>
Transform == /\ phase = "transform" /\ phase' = "done"
             /\ derived' = IF Fault = "stale-ascii" THEN <<128>>
                           ELSE IF raw = <<256>> THEN <<>> ELSE SubSeq(raw,1,IF Len(raw) = 0 THEN 0 ELSE 1)
             /\ snapshot' = IF Fault = "reevaluate" THEN Equal(derived',needle,enc,needleEnc)
                            ELSE snapshot
             /\ UNCHANGED <<raw,enc,needle,needleEnc>>
Next == Compare \/ Transform \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
KnownPrefix == snapshot => (IF raw = <<256>> THEN FALSE ELSE Prefix(raw,needle))
Parity == /\ phase # "compare" => (snapshot = Actual /\ KnownPrefix)
          /\ phase = "done" => ((IF raw = <<256>> THEN TRUE ELSE Ascii(raw)) => Ascii(derived))
EventuallyDone == <>(phase = "done")
====
