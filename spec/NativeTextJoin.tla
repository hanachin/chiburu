--------------------------- MODULE NativeTextJoin ---------------------------
EXTENDS Integers
CONSTANT Bug
Modes == {"UTF8", "Binary", "ASCII"}
VARIABLES count, ascii, mode, known, done, admitted
vars == <<count, ascii, mode, known, done, admitted>>
Init == /\ count \in 1..2 /\ ascii \in [1..2 -> BOOLEAN]
        /\ mode \in [1..2 -> Modes] /\ known \in [1..2 -> BOOLEAN]
        /\ done = FALSE /\ admitted = FALSE
Compatible == count = 1 \/ ascii[1] \/ ascii[2] \/ mode[1] = mode[2]
Run == /\ ~done /\ done' = TRUE
       /\ admitted' = (count = 1 \/ ascii[1] \/ ascii[2]
                     \/ (mode[1] = mode[2] /\ known[1] /\ known[2])
                     \/ (Bug = "guess-encoding" /\ (~known[1] \/ ~known[2])))
       /\ UNCHANGED <<count, ascii, mode, known>>
Finish == done /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == done => ((admitted => Compatible) /\ (count = 1 => admitted))
EventuallyDone == <>done
=============================================================================
