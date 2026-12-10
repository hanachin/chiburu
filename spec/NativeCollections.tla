----------------------- MODULE NativeCollections -----------------------
EXTENDS Naturals, Sequences
CONSTANTS MaxItems, Bug
VARIABLES input, index, stack, alias, snapshot, carried, domain
vars == <<input, index, stack, alias, snapshot, carried, domain>>
Tokens == {"", "a", "b", ".."}
Nil == "nil"
Inputs == UNION { [1..n -> Tokens] : n \in 0..MaxItems }

Pop(s) == IF Len(s) = 0 THEN s ELSE SubSeq(s, 1, Len(s) - 1)
Transfer(s, x) == CASE x = "" -> s
                   [] x = ".." -> Pop(s)
                   [] OTHER -> Append(s, x)
RECURSIVE Reference(_, _)
Reference(xs, n) == IF n = 0 THEN <<>>
                    ELSE Transfer(Reference(xs, n - 1), xs[n])
Acc(n) == IF n = 0 THEN Nil ELSE input[1]
TypeOf(value) == IF value = Nil THEN "nil" ELSE "string"

Init == /\ input \in Inputs /\ index = 0
        /\ stack = <<>> /\ alias = <<>> /\ snapshot = <<>>
        /\ carried = Nil /\ domain = {"nil"}
Step == /\ index < Len(input)
        /\ LET item == input[index + 1]
               nextStack == IF Bug = "wrong-pop" /\ item = ".."
                            THEN stack ELSE Transfer(stack, item)
           IN /\ stack' = nextStack
              /\ alias' = IF Bug = "stale-alias" THEN alias ELSE nextStack
              /\ snapshot' = IF Bug = "mutate-snapshot" THEN nextStack ELSE snapshot
              /\ carried' = IF carried = Nil THEN item ELSE carried
              /\ domain' = IF Bug = "miss-widening" THEN domain ELSE domain \cup {TypeOf(carried')}
        /\ index' = index + 1 /\ UNCHANGED input
Done == index = Len(input)
Finish == Done /\ UNCHANGED vars
Spec == Init /\ [][Step \/ Finish]_vars /\ WF_vars(Step)

StackParity == stack = Reference(input, index)
SharedIdentity == alias = stack
SnapshotIsolation == snapshot = <<>>
CarryParity == carried = Acc(index)
CarryType == TypeOf(carried) \in domain /\ domain \subseteq {"nil", "string"}
EventuallyDone == <>Done
=============================================================================
