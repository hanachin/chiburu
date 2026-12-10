----------------------- MODULE NativeHexSubstitution -----------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES input, at, output, last
vars == <<input, at, output, last>>
Alphabet == {"%", "0", "a", "+", "g"}
Digit(c) == CASE c = "0" -> 0 [] c = "a" -> 10 [] OTHER -> 16
Matches(s, i) ==
    IF i + 2 <= Len(s) THEN s[i] = "%" /\ Digit(s[i + 1]) < 16 /\ Digit(s[i + 2]) < 16
    ELSE FALSE
Byte(s, i) == 16 * Digit(s[i + 1]) + Digit(s[i + 2])
RECURSIVE Reference(_, _)
Reference(s, i) ==
    IF i > Len(s) THEN [text |-> <<>>, last |-> 0]
    ELSE IF Matches(s, i)
         THEN LET rest == Reference(s, i + 3)
              IN [text |-> <<Byte(s, i)>> \o rest.text,
                  last |-> IF rest.last = 0 THEN i ELSE rest.last]
         ELSE LET rest == Reference(s, i + 1)
              IN [text |-> <<s[i]>> \o rest.text, last |-> rest.last]
Init == /\ input \in UNION {[1..n -> Alphabet] : n \in 0..4}
        /\ at = 1 /\ output = <<>> /\ last = 0
Scan == /\ at <= Len(input)
        /\ IF Matches(input, at)
           THEN /\ at' = at + (IF Bug = "consume-two" THEN 2 ELSE 3)
                /\ output' = Append(output, Byte(input, at))
                /\ last' = IF Bug = "drop-backref" THEN 0 ELSE at
           ELSE /\ at' = at + 1
                /\ output' = Append(output, IF Bug = "form-plus" /\ input[at] = "+" THEN " " ELSE input[at])
                /\ UNCHANGED last
        /\ UNCHANGED input
Done == at > Len(input)
Spec == Init /\ [][Scan \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Scan)
Parity == Done => [text |-> output, last |-> last] = Reference(input, 1)
EventuallyDone == <>Done
============================================================================
