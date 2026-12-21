## Validate by running `kustomize build` myself for each kustomization.
## This will already check if there are no errors in paths or patches.

CLUSTERS := \
	desk8s \
	rack8s

clean:
	rm -rf build/

build-folder-%: CLUSTER    = $(word 1,$(subst @, ,$*))
build-folder-%:
	mkdir -p build/$(CLUSTER)

flate-build-%: CLUSTER    = $(word 1,$(subst @, ,$*))
flate-build-%:
	@echo target: $*
	flate build -p ./kubernetes/clusters/$(CLUSTER) > build/$(CLUSTER)/flate-build.yaml
$(foreach c,$(CLUSTERS),$(eval flate-build-$(c): build-folder-$(c)))

flate-build: $(addprefix flate-build-,$(CLUSTERS))

flate-test-%: CLUSTER    = $(word 1,$(subst @, ,$*))
flate-test-%:
	flate test -p ./kubernetes/clusters/$(CLUSTER)
$(foreach c,$(CLUSTERS),$(eval flate-test-$(c): build-folder-$(c)))

flate-test: $(addprefix flate-test-,$(CLUSTERS))

flate-diff-%: CLUSTER    = $(word 1,$(subst @, ,$*))
flate-diff-%:
	@echo diff target: $*
	flate diff all -p ./kubernetes/clusters/$(CLUSTER) --base main --output diff > build/$(CLUSTER)/flate.diff
$(foreach c,$(CLUSTERS),$(eval flate-diff-$(c): build-folder-$(c)))


flate-diff: $(addprefix flate-diff-,$(CLUSTERS))

test: flate-test flate-build flate-diff
