# Gateway usage signing on EKS

Use this Terraform example before deploying the Braintrust AI Gateway with Helm
on an existing EKS cluster. Terraform creates the signing key, grants
`kms:Sign` to the Gateway's EKS Pod Identity role, and writes the signer ARN and
public key to the `braintrust-gateway-usage` Secret. Helm consumes this Secret
with its default settings. The private key stays in AWS KMS.

The cluster needs EKS Pod Identity support, an existing Helm release namespace,
and access to the regional KMS endpoint from the Gateway pods. Use AWS credentials
that can provision the AWS resources and write the Secret in that namespace.

```bash
terraform init
terraform apply -var='region=us-east-1' -var='cluster_name=my-eks-cluster'
```

Set `namespace` to the release's namespace and `gateway_service_account_name` to
the chart's `aiGateway.serviceAccount.name` if either differs from the defaults.
Then deploy or upgrade the Helm release with `aiGateway.enabled=true`.

For Gateway service accounts that already have an IAM role, retain that identity
and use the [caller-managed signing setup](../../braintrust/README.md#ai-gateway-usage-signing).
During an upgrade, preserve any existing trusted signer through the rollout.
