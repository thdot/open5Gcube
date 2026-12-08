# Built with -march=native (UHD, osmo-trx), they only run on the CPU they were
# built for: not published in the container registry
REGISTRY_EXCLUDE += oai-ran srsran-4g srsran-project ocudu osmocom-trx        \
                    misc-falcon misc-ltesniffer misc-nrscope

docker-build-srsran: docker-build-srsran-4g docker-build-srsran-project
docker-build-srsran-4g docker-build-srsran-project: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p srsran/$(word 4,$(subst -, ,$@)) -t proxy
	$(call docker-build-remotely,${DOCKER_RAN_HOSTS})
docker-build-srsran-4g-at-% docker-build-srsran-project-at-%:
	${DOCKER_BUILD} -m o5gc -p srsran/$(word 4,$(subst -, ,$@)) -h $*

docker-build-ocudu: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p ocudu -t proxy
	$(call docker-build-remotely,${DOCKER_RAN_HOSTS})
docker-build-ocudu-at-%:
	${DOCKER_BUILD} -m o5gc -p ocudu -h $*

OPEN5GS_VERSIONS = $(filter-out latest,$(call image_versions,open5gs))
docker-build-open5gs: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p open5gs --version-arg OPEN5GS_VERSION          \
	    $(addprefix -v ,${OPEN5GS_VERSIONS} latest)

OAI_RAN_VERSIONS = $(call image_versions,oai-ran)
docker-build-oai-ran: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p oai -i ran -t proxy --version-arg VERSION      \
	    $(addprefix -v ,${OAI_RAN_VERSIONS})
	$(call docker-build-remotely,${DOCKER_RAN_HOSTS})
docker-build-oai-ran-at-%:
	${DOCKER_BUILD} -m o5gc -p oai -i ran -h $* --version-arg VERSION         \
	    $(addprefix -v ,${OAI_RAN_VERSIONS})

OAI_CORE_IMAGES = amf ausf lmf nrf smf udm udr upf
docker-build-oai-core:
	$(MAKE) ${PARALLEL_JOBS} RUN_PARALLEL=1 $(foreach img,${OAI_CORE_IMAGES},docker-build-oai-${img})
	$(call docker_image_ls,oai-*)

OAI_CN5G_VERSIONS = $(sort $(foreach img,${OAI_CORE_IMAGES},$(filter-out latest,$(call image_versions,oai-${img}))))
OAI_CN5G_BUILD_VERSIONS = --version-arg OAI_CN5G_VERSION                      \
    $(addprefix -v ,${OAI_CN5G_VERSIONS} latest)
docker-build-oai-cn5g-base: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p oai -i cn5g-base ${OAI_CN5G_BUILD_VERSIONS}

docker-build-oai-amf docker-build-oai-ausf docker-build-oai-lmf               \
docker-build-oai-nrf docker-build-oai-smf docker-build-oai-udm                \
docker-build-oai-udr docker-build-oai-upf: docker-build-oai-cn5g-base
	${DOCKER_BUILD} -m o5gc -p oai -i $@ ${OAI_CN5G_BUILD_VERSIONS}

OSMOCOM_IMAGES = base hlr mgw stp msc bts trx bsc ggsn sgsn pcu cbc
docker-build-osmocom: $(foreach img,${OSMOCOM_IMAGES},docker-build-osmocom-${img})
	$(call docker_image_ls,osmocom-*)
docker-build-osmocom-base: docker-build-o5gc-base
	$(call docker-build-remotely,localhost ${DOCKER_RAN_HOSTS})
docker-build-osmocom-msc docker-build-osmocom-bsc:                            \
        docker-build-osmocom-hlr docker-build-osmocom-mgw docker-build-osmocom-stp
docker-build-osmocom-sgsn: docker-build-osmocom-hlr docker-build-osmocom-ggsn
docker-build-osmocom-%: docker-build-osmocom-base
	${DOCKER_BUILD} -m o5gc -p osmocom -i $*
docker-build-osmocom-trx: docker-build-osmocom-base
	${DOCKER_BUILD} -m o5gc -p osmocom -i trx -t proxy
	$(call docker-build-remotely,${DOCKER_RAN_HOSTS})
docker-build-osmocom-base-at-% docker-build-osmocom-trx-at-%:
	${DOCKER_BUILD} -m o5gc -p osmocom -i $(word 4,$(subst -, ,$@)) -h $*

docker-build-volte: docker-build-volte-kamailio docker-build-volte-fhoss      \
                    docker-build-volte-dns docker-build-volte-rtpengine
	docker image ls o5gc/volte-*
docker-build-volte-%: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p volte/$*

docker-build-ueransim docker-build-packetrusher                               \
docker-build-mysql docker-build-free5gc: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p $@

docker-build-ellacore: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p ellacore
docker-build-ellacore-ims docker-build-ellacore-smsc: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p ellacore -i $@

docker-build-misc-falcon docker-build-misc-sigdigger                          \
docker-build-misc-ltesniffer docker-build-misc-swagger: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p misc -i $@
docker-build-misc-nrscope: docker-build-o5gc-base
	${DOCKER_BUILD} -m o5gc -p srsran/4g -t develop -v develop
	${DOCKER_BUILD} -m o5gc -p misc -i nrscope

# the other stacks: run-<stack> and stop-<stack> from their x-o5gc-profiles
RFSIM_STACKS = oai-5g-basic oai-5g-minimalist oairan-open5gs-5g oairan-free5gc-5g
$(foreach stack,${RFSIM_STACKS},run-${stack}-rfsim): run-%-rfsim: docker-cleanup
	OAI_RFSIM_ENABLE=1 $(call run_stack,o5gc,$*,gnb core ue)
$(foreach stack,${RFSIM_STACKS},stop-${stack}-rfsim): stop-%-rfsim:
	$(call stop_stack,o5gc,$*)

# profiles that are not in x-o5gc-profiles
run-oai-5g-basic-ue run-oai-5g-minimalist-ue: run-%: docker-cleanup
	$(call run_stack,o5gc,$*)

VOLTE_ENV = ${ENV_DIR}/o5gc/srsran-open5gs-4g-volte.env
volte-sms-profile = $(if $(subst SMS-over-SGs,,$(call get_env,SMS_DOMAIN,${VOLTE_ENV})),smsc,osmocom)
run-srsran-open5gs-4g-volte: ${VOLTE_ENV} docker-cleanup  ##
	$(call run_stack,o5gc,srsran-open5gs-4g-volte,enb core volte ${volte-sms-profile})
run-srsran-open5gs-4g-volte-core: ${VOLTE_ENV} docker-cleanup
	$(call run_stack,o5gc,srsran-open5gs-4g-volte,core volte ${volte-sms-profile})
run-srsran-open5gs-4g-volte-enb: docker-cleanup
	$(call run_stack,o5gc,srsran-open5gs-4g-volte,enb)
stop-srsran-open5gs-4g-volte:  ##
	$(call stop_stack,o5gc,srsran-open5gs-4g-volte)

run-oai-upf-iperf:
	docker exec upf iperf3 -s

run-oai-ran-tracer-enb run-oai-ran-tracer-gnb:  ##
run-oai-ran-tracer-%:
	cd docker/oai; export OAI_TRACEE=$*;                                      \
	$(DOCKER_COMPOSE) --profile=oai-ran-tracer up

run-oai-ran-macpdu2wireshark-enb run-oai-ran-macpdu2wireshark-gnb:  ##
run-oai-ran-macpdu2wireshark-%:
	cd docker/oai; export OAI_TRACEE=$*;                                      \
	$(DOCKER_COMPOSE) --profile=oai-ran-macpdu2wireshark up

DOCKER_RUN_SRSRAN_4G = docker run --rm --privileged --tty                     \
    --entrypoint /bin/bash --volume="/dev/bus/usb:/dev/bus/usb" o5gc/srsran-4g
run-srsran-4g-cell_search: ${O5GC_ENV}  ##
	source ${O5GC_ENV};                                                       \
	${DOCKER_RUN_SRSRAN_4G} -xc "build/lib/examples/cell_search               \
	    -b $${EUTRA_BAND} -s $${EUTRA_ARFCN_DL} -e $$((EUTRA_ARFCN_DL+1))"
run-srsran-4g-cell_search-band: ${O5GC_ENV}  ##
	source ${O5GC_ENV};                                                       \
	${DOCKER_RUN_SRSRAN_4G} -xc "build/lib/examples/cell_search               \
	    -b $${EUTRA_BAND}"
run-srsran-4g-cell_measurement: ${O5GC_ENV}  ##
	source ${O5GC_ENV};                                                       \
	${DOCKER_RUN_SRSRAN_4G} -xc "build/lib/examples/cell_measurement -d       \
	    -f $$(scripts/band_helper.py earfcn_to_freq_dl $${EUTRA_BAND} $${EUTRA_ARFCN_DL})"

run-sigdigger run-swagger-ui: .xhost  ##
	cd modules/o5gc/docker/misc;                                              \
	$(DOCKER_COMPOSE) --profile=$(subst run-,,$@) up
