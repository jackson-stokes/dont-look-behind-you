# PROMPTLOG

### Jackson Stokes

## Episode 1 - 10/21

Gage’s [HARDWARE.md](http://HARDWARE.md) said something that [DESIGN.md](http://DESIGN.md) no longer did.

**ME**: [HARDWARE.md](http://HARDWARE.md) still says “Neither sensor alone raises the alert”.

Claude said: the radar alone does raise APPROACHING, and one sensor warns on its own when the other is lost. It also found 2 more lines in his file that disagreed with the design. 

**ME**: yeah let’s fix those 2 as well. i will make them all into one PR for him to review.

**What changed**: the 3 [HARDWARE.md](http://HARDWARE.md) fixes went to Gage in a PR, and his decoder later passed both test runs with no changes. 

## Episode 2 - 10/25

**ME:** i added an evidence file. add that to the last commit please

Claude read the evidence capture logs and pointed out some gaps that meant the 1 second timeout would mark a healthy radar as lost between every pair of frames so that the warning state would keep flipping back and forth. 

**What changed**: the radar loss timeout went from 1 second to 3 seconds and covers one empty frame plus one missed frame. 2 missed frames in a row still count as a loss. 

## Episode 3 - 11/12

Fusion keeps a warning on for 500 ms after the sensors stop seeing something so the LED doesn’t flicker. One of the unit tests was missing that check. 

**ME:** The one for testrightradarlost looks like it may fail. will you double check that one?

Claude found the mistake and found the same in another test as well. “the two hold tests you were right to question; test_sonar had the same mistake, and both are fixed.”

**What changed:** both tests fixed.

## Episode 4 - 11/27

The plan for Mech C gave each process a priority with the supervisor at 90, sensors 60, hub 70, alert 80. The plan only talked about setting priorities at startup, so then if a process crashed and restarted, it would come back online with no priority. 

**ME:** we should also make sure that restarted children keep priority

**What changed:** supervisor sets each child’s priority every time it starts rather than just at startup. 

## Episode 5 - 11/27

The plan said the function that ranks alert states by urgency would be put in pattern.c, but then the diff put it in alert.c as a private function. We need to be able to test this function.

**ME:** you put the urgency helper as a private function here. the plan was to put it in pattern.c so it can be tested.

**What changed**: it moved to pattern.c as pattern_urgency() with it’s own unit tests.

## Episode 6 - 11/30

The memcheck plan built a 3x loop into make memcheck so that every run would take a long time in Docker and extremely long on the Pi. Apparently valgrind is very slow on raspberry pis.

**ME:** don’t build 3x loop into the target. it runs the script one time. the pi will way too long with this. for this steps verification, run make memcheck 3 times by hand with outputs.

**What changed:** the target runs one time, and the 3 runs were done by hand for that step which all passed. 

## Episode 7 - 11/30

Valgrind flagged a test that writes to fd -1 on purpose. Claude wants to add a valgrind suppression to hide it. 

**ME:** why would you add suppression instead of a real fd that cant be written to or something?

Claude agrees, “A read-only fd yields the same EBADF from write and hides nothing from valgrind, so I’m switching the test to that while keeping its assertion unchanged.”

**What changed:** the test opens a read-only file and writes to that instead of using suppression. 

Here, suppressing anything in valgrind just felt like a mistake to me. 

## Episode 8 - 12/1

Claude revised the soak plan and in doing so, it dropped the physical sensor unploug and kept only software faults.

**ME:** don’t get rid of the physical unplug. we still need that.

Claude brought it back for 60 seconds. 

**ME:** the soak’s radar lasts about 10 minutes, not 60 seconds. update this.

**What changed**: the soak has a 10 minute radar unplug between a hub crash and sonar hang with markers before and after so that the checker can time it. 

## Episode 9 - 12/1

The soak told the processes to save some data to a folder that was never created, which I feel like  would just be a failed write  since it’s missing.

**ME:** that /var/lib/dlby/lat folder isn’t created and does not have lat/ in it. double check this.

**What changed**: config now has systemd create the folder. Without this, the 48 hour soak would have lost latency data without errors.