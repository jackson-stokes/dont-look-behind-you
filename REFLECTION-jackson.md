# REFLECTION

### Jackson Stokes

Claude was best for me with code that didn’t need to touch hardware and had plenty of tests. The fusion state machine, alert patterns, latency histograms, and store’s crash log were just logic and all were run through Docker, so it was a breeze with Claude. When something failed, Claude usually found the cause and fixed it very quickly. It was also good at keeping the docs updated and consistent. Though I did have to remind it a few times, it was still much easier than updating them all by hand throughout the process and especially when the theory was difficult for me to understand. It found places where the docs disagreed, and it also read the evidence files that I gave it with seemingly no problems. For example, when i added the bench capture, it caught the radar frame gaps on its own. 

Claude was least reliable with the things it couldn’t see or access like the breadboard and the Pi and just filled gaps with educated guesses. With the sensors, the design just assumed that the sensor would send 10 framer per second, but the bench capture showed a frame around every 1.4 seconds, so the timeout would have marked it as lost every time. Additionally, Docker doesn’t have systemd, real time priorities, and it has a different version of valgrind than Raspberry Pi’s do, so some things would pass in Docker that hadn’t been tested. 

In M4, alert started measuring how long it took from a sensor reading to the LED actually turning on, and Claude recorded that whenever the warning got urgent. However, it did this even when the write to the LED failed, so then the latency numbers could say that it lit up when it in fact did not. Luckily, I caught this by asking “did the write success check go in?” 

If I were to do anything different, I’d get the hardware evidence into the repo earlier so that Claude could work with real data instead of just assumptions. 

This project sort of amazed me though. It’s not something I could have ever built on my own, so it’s really cool to have worked on something this complex with 10’s of thousands of lines of code.