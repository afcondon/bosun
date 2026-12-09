// node hosts no groups: a service that declares one is launched as the plain
// process its `command` names, so these two are never called.
export const hostsGroups = false;

export const hostGroupImpl = (name, _port, _start) => {
  throw new Error(`bosun: node cannot host group ${name} in this process`);
};

export const dropGroupImpl = (_name) => false;

export const ownPidImpl = () => process.pid;
