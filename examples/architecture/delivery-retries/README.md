# Delivery retries

Run `mix run --no-start examples/architecture/delivery-retries/test.exs` at the repository root. This example starts its own queue, acknowledgement tracker and supervisors in a fresh VM. Run it separately from the application. The HTTP responses, direct delivery and resource probes are simulated.

The queue can look empty while a worker is waiting for an HTTP response. The owner counts both queued and claimed work, holds the claim through retries and monitors each worker. After ingress stops, drain waits for both counts to reach zero. Optional background checks restore disk and upload eligibility independently. A real probe would have to test the right resource without sending customer traffic.

This sketch requires one owner and every worker must use it. Losing the owner or the original ETS table can lose direct work. Retry exhaustion leaves spooled work eligible for redelivery. Direct work has no durable copy. A lost reply can duplicate delivery. Map permanent failures per adapter and bound retry delays before considering production use.
