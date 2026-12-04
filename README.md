# zabbix-proxy-capacity-planning
Zabbix Proxy capacity planning: buffering theory, sizing formulas, and database diagnostic scripts.

## Introduction
This repository is a response to real-world challenges I encountered while working with Zabbix in production. Due to poor planning in an infrastructure consisting of Zabbix Server and Zabbix Proxies, the proxy storage filled up very quickly during a Zabbix Server outage. This is unacceptable in a live environment, where stored historical data can be crucial for future troubleshooting or disaster recovery. In this repository, I cover the theory behind storage capacity planning, as well as how to measure and interpret key metrics.

## Theory 
Zabbix Proxy operates in **store-and-forward** mode, so it is quite a challenge to predict the proper storage capacity. The calculations are a bit more complex when there is a need to keep storing data during an outage for example when the Server goes down on Friday and no one can restore it till Monday. Zabbix configuration is based on a configuration file, typically located at `/etc/zabbix/zabbix_proxy.conf`. To consciously implement such changes you need to familiarize yourself with some terms regarding Zabbix Server and Zabbix Proxy. 
> Most of the theory was based on the official Zabbix documentation. 

### Basic parameters
| Parameter | Location | Description |
| :--- | :--- | :--- |
| **`NVPS`** | Zabbix Server / Zabbix Proxy | **New Values Per Second** – the number of new values delivered to the Proxy or Server per second. A single value takes ~90 bytes (depending on the database engine).<br>**NOTE:** If text data is collected (e.g., **Windows Event Log, Syslog**), a single record can take up to several hundred bytes. |
| **`ProxyOfflineBuffer=N`** | Zabbix Proxy:<br>`/etc/zabbix/zabbix_proxy.conf` | **N:** How many hours data will be kept in case the Zabbix Server becomes unavailable.<br>Default: `1h`, range: `1–720h`. |
| **`ProxyLocalBuffer=N`** | Zabbix Proxy:<br>`/etc/zabbix/zabbix_proxy.conf` | **N:** How many hours Zabbix Proxy will buffer data locally even after it has been synchronized with the Zabbix Server. According to the documentation, useful if third-party applications read from the proxy database.<br>Default: `0h`. |
| **`ProxyBufferMode=<mode>`** | Zabbix Proxy:<br>`/etc/zabbix/zabbix_proxy.conf` | Defines the buffer storage mechanism. 3 options are available:<br>• **`disk`** *(default)* – data is stored in the database and sent to Zabbix Server from there.<br>• **`hybrid`** – works like `memory`, but if the memory buffer fills up, data is flushed to the database (`disk`) and sent to the Server from there. Stopping Zabbix Proxy also flushes the buffer to the database.<br>• **`memory`** – data is stored in RAM and sent directly from memory. If the buffer overflows, old data is discarded. Stopping Zabbix Proxy wipes the buffer *(data never touches the disk — ignored in disk sizing)*. |
| **`HousekeepingFrequency=N`** | Zabbix Proxy:<br>`/etc/zabbix/zabbix_proxy.conf` | **N:** How often (in hours) the Zabbix Proxy Housekeeper cleans up processed/expired data from the buffer.<br>Default: `1h`, range: `1–24h`. |
| **`ProxyMemoryBufferSize=N`** | Zabbix Proxy:<br>`/etc/zabbix/zabbix_proxy.conf` | **N:** Size of the in-memory buffer used in `hybrid` and `memory` modes (e.g., `64M`, `256M`, `1G`).<br>**NOTE:** If set to `0` (default), `hybrid` mode immediately falls back to writing everything to disk.<br>Default: `0`, range: `0` or `128K–2G`. |
| **`ProxyMemoryBufferAge=N`** | Zabbix Proxy:<br>`/etc/zabbix/zabbix_proxy.conf` | **N:** Maximum age (in seconds) of data in the memory buffer. In `hybrid` mode, records older than `N` seconds are flushed to disk even if memory is not full.<br>Default: `0` (disabled), range: `0–864000` (10 days). |


## Calculations 
In order to prepare a resilient environment we should make an attempt to predict space needed for storing buffered data.

Variables:
- **NVPS** – New Values Per Second on proxy
- **HA** – High Availability failover multiplier (how much the load on a proxy increases if other nodes fail)
- **S** – average record size (baseline: `100 bytes` (includes `~90 B` payload + safety margin))
- **O** – database overhead factor: `1.5` (PostgreSQL/MySQL) or `2.0` (SQLite)
- **H** – Housekeeper cycle (in seconds)
- **T<sub>off</sub>** – `ProxyOfflineBuffer` in seconds
- **T<sub>loc</sub>** – `ProxyLocalBuffer` in seconds
### Scenario 1 - Working in _disk_ mode

$$
\text{STORAGE} = (\text{NVPS} \times HA) \times S \times (T_{off} + T_{loc} + H) \times O
$$

### Scenario 2 - Working in _hybrid_ mode

$$
\text{STORAGE} = (\text{NVPS} \times HA) \times S \times (T_{off} + T_{loc}) \times O
$$

We get rid of a housekeeper cycle (**H**) because during trouble-free operation Zabbix Proxy doesn't use disk storage.

#### Example 1
Let's say we would like to store data in case of a Server failure on Friday and during Weekend no one can restore it. Then we would need data from three days (259200 seconds). Our infrastructure consists of one Zabbix Proxy, so failure won't change the HA multiplier. Let's say we use SQLite. Also assume that average record size is 100 byes and our proxy handles 500 NVPS.. For different scenarios that's how we would calculate needed space:
- **Hybrid mode:** $STORAGE = (500×1)×100×(259200+0)×2.0=24.14GB$
- **Disk mode:** $STORAGE = (500×1)×100×(259200+0+3600)×2.0=24.48GB$
#### Example 2
If we have 2 proxies (NVPS is still 500) and one of them would fail in case of a simultaneous server failure to protect our data against this scenario we would need to calculate storage this way:
- **Hybrid mode:** $STORAGE = (500×2)×100×(259200+0)×2.0=48.28GB$
- **Disk mode:** $STORAGE = (500×2)×100×(259200+0+3600)×2.0=48.95GB$

### Scenario 3 - Sizing RAM for _hybrid_ / _memory_ mode

When using `ProxyBufferMode=hybrid`, disk sizing still follows **Scenario 2**, because multi-day outages will exceed RAM capacity and spill over to disk. However, you also need to size `ProxyMemoryBufferSize` so that normal operation and brief network/server hiccups do not trigger unnecessary disk writes:

$$
\text{RAM} = (\text{NVPS} \times HA) \times S \times T_{ram} \times O_{mem}
$$

Where:
- **T<sub>ram</sub>** – target outage duration to absorb purely in RAM before spilling to disk (in seconds)
- **O<sub>mem</sub>** – in-memory metadata/allocator overhead factor (typically `1.2`)

> **Important:** Setting `ProxyBufferMode=hybrid` alone is not enough—you must explicitly configure `ProxyMemoryBufferSize` (default is `0`, which forces immediate disk fallback). Note also that Zabbix caps `ProxyMemoryBufferSize` at `2G`.

#### Example 3 (RAM sizing for 1000 NVPS)
Suppose our proxy handles `1000` NVPS (`S = 100` bytes, `O_mem = 1.2`) in an HA pair (`HA = 2`), and we want to absorb a **15-minute** (`900` seconds) Zabbix Server restart or network blip entirely in RAM without touching the disk:

- **Required RAM:** $\text{RAM} = (1000 \times 2) \times 100 \times 900 \times 1.2 = 206.00\text{ MB}$

In this case, configuring `ProxyMemoryBufferSize=256M` ensures zero disk I/O during normal operation and short maintenance windows, while still falling back to disk storage during prolonged outages.
