---- MODULE NativeWasmJoins ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, done, observed
Vars == <<input, done, observed>>

Inputs == [x: 0..1, y: 0..1, otherEqual: BOOLEAN, privateCall: BOOLEAN,
           writeFirst: BOOLEAN, bypass: BOOLEAN, sameType: BOOLEAN, left: BOOLEAN]
Init == /\ input \in Inputs /\ done = FALSE /\ observed = <<>>
\* The second direct site, or a call through a public signature, may differ.
CanAlias(i) == /\ i.x = i.y /\ (i.otherEqual \/ Fault = "first-site")
               /\ (i.privateCall \/ Fault = "public")
               /\ (~i.writeFirst \/ Fault = "mutable")
Pair(i, x, y, alias) == LET first == IF i.writeFirst THEN 2 ELSE x
                         IN <<first, IF alias THEN first ELSE y>>
Sites(i, alias) == <<Pair(i, i.x, i.y, alias),
                     Pair(i, i.x, IF i.otherEqual THEN i.y ELSE 1-i.y, alias),
                     IF i.privateCall THEN <<>> ELSE Pair(i, 0, 1, alias)>>
\* A shared typed suffix runs once after normal fall-through and never on bypass.
Suffix(i, moved) == IF i.bypass
                    THEN IF moved THEN <<"effect">> ELSE <<>>
                    ELSE <<IF moved /\ ~i.sameType THEN "wrong-type" ELSE "effect",
                           IF i.left THEN i.x ELSE i.y>>
Trace(i, alias, moved) == <<Sites(i, alias), Suffix(i, moved)>>
Run == /\ ~done /\ done' = TRUE /\ UNCHANGED input
       /\ observed' = Trace(input, CanAlias(input),
            (~input.bypass \/ Fault = "bypass") /\ (input.sameType \/ Fault = "type"))
Next == Run \/ (done /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Run)
Parity == done => observed = Trace(input, FALSE, FALSE)
EventuallyDone == <>done
====
