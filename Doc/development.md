## Develop Own Stacks
To define a new Stack, create a sub-directory in the ``stacks/`` folder of a module (for example
``modules/o5gc/stacks/<stackname>``) and add a ``docker-compose.yaml`` file. The easiest way is
to use an existing Stack as a template.

List the profiles that ``make run-<stackname>`` starts at the top of the ``docker-compose.yaml``:
```yaml
x-o5gc-profiles: [ gnb, core ]
```
This gives the targets ``run-<stackname>``, ``stop-<stackname>`` and ``run-<stackname>-<profile>``
for each of these profiles. ``stop-<stackname>`` stops all services of the Stack. Settings of the
Stack, like ``OAI_CN5G_TYPE=basic``, go into the ``settings.env`` file next to the
``docker-compose.yaml``. ``make list-stacks`` lists all Stacks with their profiles.

Targets for other profiles, or for a Stack whose profiles depend on its settings (then without
``x-o5gc-profiles``), go into the module's ``targets.mk`` file, using the ``run_stack`` and
``stop_stack`` macros:
```makefile
run-<stackname>-ue: docker-cleanup
    $(call run_stack,<module>,<stackname>,ue)
run-<stackname>: docker-cleanup  ##
    $(call run_stack,<module>,<stackname>,gnb core)
stop-<stackname>:  ##
    $(call stop_stack,<module>,<stackname>)
```

## Use external Core Networks / RANs
The use of ``macvlan`` to interconnect the Docker container across the hosts, makes the integration
of external Cores / RANs very easy. First, an IP address from the ``corenet`` subnet (default
``192.168.70.0/24``) must be configured at the external host. Then, this IP address must be set for
the corresponding component in the [``networks.env``](user_guide.md#networksenv) settings files,
for example for the gNB:
```shell
GNB_IP_ADDR=192.168.70.XXX
```
Last, connect the external host to the *open5Gcube* via the switch and start the desired part
of a Stack, like
```console
make run-oairan-open5gs-5g-core
```
