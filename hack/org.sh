# The organisation. Source, do not execute.
# ci_org is fixed: verify-image.sh trusts signatures from its ci only, and callers must use its ci. gh_org locates
# repositories and images: SEALHOUSE_ORG, else the running workflow's owner, else ci_org.
ci_org=securesign-pqc
gh_org="${SEALHOUSE_ORG:-${GITHUB_REPOSITORY_OWNER:-${ci_org}}}"
