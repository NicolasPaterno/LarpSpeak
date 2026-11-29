# Terraform with its providers baked in at build time, so `apply` runs offline.
FROM hashicorp/terraform:1.17.2
WORKDIR /tf
COPY *.tf ./
RUN terraform init -input=false
ENTRYPOINT ["terraform"]
