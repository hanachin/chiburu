---- MODULE NativeRequestDiscovery ----
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault

\* One visit represents the work to decide an unresolved source branch.
\* A learned fact is visible to that visit, as in the entry work queue.
Site(name, fact, scope) == [name |-> name, fact |-> fact, scope |-> scope]
Program == <<Site("a", 0, "entry"), Site("a", 1, "entry"),
              Site("a", 0, "entry"), Site("a", 0, "entry"),
              Site("a", 2, "entry"), Site("a", 0, "nested"),
              Site("a", 0, "dispatch-changed"), Site("a", 0, "constants-changed"),
              Site("b", 0, "entry")>>
Positions == 1..Len(Program)
Sides == {0, 1}
Sites == {Program[i].name : i \in Positions}
FullGraph == Positions \X Sides
EmptySite == [revision |-> 0, visits |-> 0, encounters |-> 0]
EmptyLedger == [site \in Sites |-> EmptySite]

VARIABLES fullForks, budget, known, passKnown, cursor, ledger, graph, deferred,
          work, closedWork, fullPasses, passes, edges, phase, output, last
vars == <<fullForks, budget, known, passKnown, cursor, ledger, graph, deferred,
          work, closedWork, fullPasses, passes, edges, phase, output, last>>

Init ==
    /\ fullForks \in {0, 2}
    /\ budget \in {3, Len(Program) + 2, 2 * Len(Program)}
    /\ known \in SUBSET {1, 2} /\ passKnown = known
    /\ cursor = 1 /\ ledger = EmptyLedger /\ graph = {} /\ deferred = 0
    /\ fullPasses = IF known = {1,2} THEN 1 ELSE 2
    /\ passes = 1 /\ edges = 0
    /\ work = 0 /\ closedWork = 0 /\ phase = "pass" /\ output = {} /\ last = <<>>

ExpectedSides(eligible, dirty, visits, encounters) ==
    IF ~eligible \/ ~dirty THEN Sides
    ELSE IF visits >= 2 THEN {}
    ELSE IF encounters < fullForks THEN Sides ELSE {(encounters + 1) % 2}

Visit ==
    /\ phase = "pass" /\ cursor \in Positions /\ work < budget
    /\ LET row == Program[cursor]
           learned == known \cup ({row.fact} \ {0})
           revision == Cardinality(learned)
           dirty == learned # passKnown
           previous == ledger[row.name]
           fresh == previous.revision # revision
           visits == IF fresh THEN 0 ELSE previous.visits
           cached == IF Fault = "keep-stale-visits" THEN previous.visits ELSE visits
           eligible == row.scope = "entry"
           sample == (dirty \/ Fault = "prune-clean")
                     /\ (eligible \/ Fault = "prune-protected-scope")
           sides == IF ~sample THEN Sides
                    ELSE IF cached >= 2 /\ Fault # "ignore-visit-limit" THEN {}
                    ELSE IF previous.encounters < fullForks THEN Sides
                    ELSE {(previous.encounters + 1) % 2}
       IN /\ known' = learned
          /\ ledger' = IF ~sample \/ sides = {} THEN ledger
                        ELSE [ledger EXCEPT ![row.name] =
                              [revision |-> revision, visits |-> cached + 1,
                               encounters |-> previous.encounters + 1]]
          /\ edges' = edges + Cardinality(sides) + (IF Fault = "repeat-edge" THEN 1 ELSE 0)
          /\ graph' = graph \cup ({cursor} \X sides)
          /\ deferred' = deferred + (IF sides = Sides THEN 0 ELSE 1)
          /\ last' = <<eligible, dirty, visits, previous.encounters, sides>>
    /\ cursor' = cursor + 1 /\ work' = work + 1
    /\ UNCHANGED <<fullForks, budget, passKnown, closedWork, fullPasses, passes, phase, output>>

Restart ==
    /\ phase = "pass" /\ cursor = Len(Program) + 1 /\ known # passKnown
    /\ passKnown' = known /\ cursor' = 1 /\ ledger' = EmptyLedger /\ deferred' = 0
    /\ graph' = IF Fault = "retain-discarded-graph" THEN graph ELSE {}
    /\ passes' = passes + (IF Fault = "repeat-pass" THEN 2 ELSE 1)
    /\ closedWork' = work /\ work' = IF Fault = "reset-total-work" THEN 0 ELSE work
    /\ last' = <<>>
    /\ UNCHANGED <<fullForks, budget, known, fullPasses, edges, phase, output>>

Publish ==
    /\ phase = "pass" /\ cursor = Len(Program) + 1
    /\ ((known = passKnown /\ deferred = 0) \/ Fault = "publish-probe")
    /\ phase' = "done" /\ output' = graph
    /\ UNCHANGED <<fullForks, budget, known, passKnown, cursor, ledger, graph, deferred,
                   work, closedWork, fullPasses, passes, edges, last>>

Exhaust ==
    /\ phase = "pass" /\ cursor \in Positions /\ work = budget
    /\ phase' = "exhausted"
    /\ UNCHANGED <<fullForks, budget, known, passKnown, cursor, ledger, graph, deferred,
                   work, closedWork, fullPasses, passes, edges, output, last>>

Next == Visit \/ Restart \/ Publish \/ Exhaust
     \/ (phase \in {"done", "exhausted"} /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

CurrentFacts == last # <<>> => last[5] = ExpectedSides(last[1], last[2], last[3], last[4])
LocalGraph == graph \subseteq ((1..(cursor - 1)) \X Sides)
TotalBudget == /\ work = closedWork + cursor - 1 /\ work <= budget
\* An unsampled traversal from the same initial facts visits all sites,
\* then repeats once if it learned either fact. Charge every edge in
\* discarded passes as well as those left in the published graph.
NoRegression == /\ passes <= fullPasses
                /\ work <= fullPasses * Len(Program)
                /\ edges <= work * Cardinality(Sides)
Publication == /\ (deferred > 0 => known # passKnown)
               /\ (phase = "done" => known = passKnown /\ deferred = 0 /\ output = FullGraph)
               /\ (phase # "done" => output = {})
EventuallyDone == <>(phase \in {"done", "exhausted"})
====
