> **WARNING: This chart requires the Braintrust Gateway.** `aiGateway.enabled` and `aiGateway.useGateway` must both be true. The chart will not install if either is false, including values kept by `helm upgrade --reuse-values`.

Before upgrading from a chart that left the Gateway off:

1. On that chart, set `aiGateway.enabled: true` and run `helm upgrade`. Wait until the Gateway pods are Ready.
2. Set `aiGateway.useGateway: true` and run `helm upgrade` again.

Setting `useGateway` in the same upgrade that first creates the Gateway pods fails API requests until those pods are Ready. An API pool that sets `GATEWAY_URL` empty is rejected, because that pool would stay on the legacy proxy.
