# Bug Report: Omniprobe Crashes When Instrumenting Triton Kernels in vLLM v0.15.1

## Environment

**Hardware:**
- AMD MI325 GPU (gfx942)

**Software Stack:**
- Docker Image: `vllm/vllm-openai-rocm:v0.15.1`
- vLLM Version: v0.15.2.dev7+g5b63d25a9.d20260505 (built from source with `python3 setup.py develop`)
- Triton Version: 3.4.0 (pre-installed in docker image)
- Python: 3.12
- ROCm: 7.x (from docker base)

**Omniprobe Setup:**
- Omniprobe Version: 0.1.0 (built from source)
- Built with Triton v3.4.0 and v3.6.0 (both produce the same error)
- Plugin: `libAMDGCNSubmitAddressMessages-triton.so`

## Issue Description

Omniprobe crashes when attempting to instrument Triton kernels during vLLM inference. The same crash occurs with both Triton v3.4.0 and v3.6.0.

## Steps to Reproduce

### 1. Start vLLM Docker Container

```bash
export HUGGING_FACE_HUB_TOKEN="<your_hf_token>"

docker run --rm -it \
  --group-add=video \
  --cap-add=SYS_PTRACE \
  --security-opt seccomp=unconfined \
  --device /dev/kfd \
  --device /dev/dri \
  --ipc=host \
  -e HUGGING_FACE_HUB_TOKEN="$HUGGING_FACE_HUB_TOKEN" \
  --entrypoint bash \
  vllm/vllm-openai-rocm:v0.15.1
```

### 2. Build vLLM from Source

```bash
# Inside the docker container at /workspace/vllm
export PYTORCH_ROCM_ARCH="gfx942"
python3 setup.py develop
```

### 3. Setup Omniprobe

```bash
# Navigate to omniprobe directory (assuming already cloned)
cd /workspace/omniprobe

# Build Triton with shared LLVM
# Note: Tested with both v3.6.0 and v3.4.0, both produce the same error
./containers/triton_install.sh --triton-version v3.4.0

# Install build dependencies
sudo apt-get update
sudo apt-get install -y git build-essential cmake ninja-build clang lld \
    libzstd-dev libomp-dev libdwarf-dev python3-dev python3-venv
sudo apt-get install -y rocm-llvm-dev

# Build omniprobe
cmake -B build \
    -DROCM_PATH=/opt/rocm \
    -DCMAKE_HIP_ARCHITECTURES=gfx942 \
    -DCMAKE_INSTALL_PREFIX=$PWD/install \
    -DTRITON_LLVM=/workspace/omniprobe/triton/llvm-project/build \
    -DINTERCEPTOR_BUILD_TESTING=ON

cmake --build build -j$(nproc)
cmake --install build

# Install additional dependency for tests
pip install pyfiglet

# Verify omniprobe tests pass
export LD_LIBRARY_PATH=/workspace/omniprobe/build:$LD_LIBRARY_PATH
./tests/run_handler_tests.sh

export TRITON_DIR=/workspace/omniprobe/triton
./tests/triton/run_test.sh
```

### 4. Create VLLM Inference Test Script

**File: `test_vllm_inference.py`**
```python
from vllm import LLM, SamplingParams

# Initialize vLLM with a small model
llm = LLM(
    model="meta-llama/Llama-3.1-8B-Instruct",
    trust_remote_code=True,
    enforce_eager=True,
    disable_log_stats=True,
)

# Simple inference test
prompts = ["Hello, how are you?", "What is your name?"]
params = SamplingParams(temperature=0.0, max_tokens=50)

outputs = llm.generate(prompts, params)
print(f"Generated {len(outputs)} outputs successfully")
```

### 5. Run Test

```bash
# Navigate to test location
cd /workspace/vllm/tools/analysis_tools/kv_cache

# Test without omniprobe (baseline)
python test_vllm_inference.py
# ✅ Works: Inference completes successfully

# Test with omniprobe
LD_LIBRARY_PATH=/workspace/omniprobe/triton/llvm-project/build/lib:/workspace/omniprobe/build:$LD_LIBRARY_PATH \
PYTHONPATH=/workspace/vllm:$PYTHONPATH \
TRITON_HIP_LLD_PATH=/opt/rocm/llvm/bin/ld.lld \
/workspace/omniprobe/build/bin/omniprobe \
  -i -a MemoryAnalysis -c ~/.triton/cache -k "reshape_and_cache.*" \
  -- python test_vllm_inference.py
# ❌ Crashes: Process dies unexpectedly
```

## Expected Behavior

Omniprobe should successfully instrument Triton kernels and execute the instrumented versions, producing WSS analysis output.

## Actual Behavior

The process crashes with the following error:

```
  ___                  _                 _          
 / _ \ _ __ ___  _ __ (_)_ __  _ __ ___ | |__   ___ 
| | | | '_ ` _ \| '_ \| | '_ \| '__/ _ \| '_ \ / _ \
| |_| | | | | | | | | | | |_) | | | (_) | |_) |  __/
 \___/|_| |_| |_|_| |_|_| .__/|_|  \___/|_.__/ \___|
                        |_|                         


Omniprobe is developed by Advanced Micro Devices, Research and Advanced Development
Copyright (c) 2026 Advanced Micro Devices. All rights reserved.

Triton cache location provided; assuming Triton run.
HANDLER: /workspace/omniprobe/build/lib/libMemoryAnalysis64.so
handlerManager: Opened/workspace/omniprobe/build/lib/libMemoryAnalysis64.so
Added /root/.triton/cache/6N4OZZ6A7L47UZPQS2WUKOYZPTVLAFIPZXHI7NU6KXFXSGSZIJQA to watch list
Added /root/.triton/cache/2UTD3O7PTAVENFUIV7H3CALT4HT4RDZXMCCU2MOXN2EGZH2WDXOQ to watch list
Added /root/.triton/cache/AQOJSYJXFTTQPNITXK6MKYDSBTDQ5CPZFGNWQHZEYKSO3N7DEVEQ to watch list
Added /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA to watch list
Added /root/.triton/cache/WDS2HUOVLJWM62LCM6AB52VZBDHDZZ2YGRHFI23C55VWB24C34AA to watch list
Loaded 92697 (user, assistant) pairs from the dataset.
Processing 2 prompts with lengths: [93, 68]
No max tokens limit - will generate until EOS token
INFO 05-05 04:47:08 [utils.py:261] non-default args: {'trust_remote_code': True, 'disable_log_stats': True, 'enforce_eager': True, 'profiler_config': ProfilerConfig(profiler='torch', torch_profiler_dir='/workspace/vllm/tools/analysis_tools/kv_cache/kv_access_trace/llama3-8B_kv_read', torch_profiler_with_stack=True, torch_profiler_with_flops=True, torch_profiler_use_gzip=True, torch_profiler_dump_cuda_time_total=True, torch_profiler_record_shapes=True, torch_profiler_with_memory=True, ignore_frontend=False, delay_iterations=0, max_iterations=0), 'model': 'meta-llama/Llama-3.1-8B-Instruct'}
The argument `trust_remote_code` is to be used with Auto classes. It has no effect here and is ignored.
The argument `trust_remote_code` is to be used with Auto classes. It has no effect here and is ignored.
INFO 05-05 04:47:10 [model.py:541] Resolved architecture: LlamaForCausalLM
INFO 05-05 04:47:10 [model.py:1561] Using max model len 131072
INFO 05-05 04:47:10 [scheduler.py:226] Chunked prefill is enabled with max_num_batched_tokens=16384.
INFO 05-05 04:47:10 [vllm.py:624] Asynchronous scheduling is enabled.
WARNING 05-05 04:47:10 [vllm.py:662] Enforce eager set, overriding optimization level to -O0
INFO 05-05 04:47:10 [vllm.py:762] Cudagraph is disabled under eager mode
[aiter] import [module_aiter_enum] under /usr/local/lib/python3.12/dist-packages/aiter/jit/module_aiter_enum.so
[2026-05-05 04:47:12] INFO core.py:477: import [module_aiter_enum] under /usr/local/lib/python3.12/dist-packages/aiter/jit/module_aiter_enum.so
WARNING 05-05 04:47:13 [system_utils.py:140] We must use the `spawn` multiprocessing start method. Overriding VLLM_WORKER_MULTIPROC_METHOD to 'spawn'. See https://docs.vllm.ai/en/latest/usage/troubleshooting.html#python-multiprocessing for more information. Reasons: CUDA is initialized
HANDLER: /workspace/omniprobe/build/lib/libMemoryAnalysis64.so
handlerManager: Opened/workspace/omniprobe/build/lib/libMemoryAnalysis64.so
Added /root/.triton/cache/6N4OZZ6A7L47UZPQS2WUKOYZPTVLAFIPZXHI7NU6KXFXSGSZIJQA to watch list
Added /root/.triton/cache/2UTD3O7PTAVENFUIV7H3CALT4HT4RDZXMCCU2MOXN2EGZH2WDXOQ to watch list
Added /root/.triton/cache/AQOJSYJXFTTQPNITXK6MKYDSBTDQ5CPZFGNWQHZEYKSO3N7DEVEQ to watch list
Added /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA to watch list
Added /root/.triton/cache/WDS2HUOVLJWM62LCM6AB52VZBDHDZZ2YGRHFI23C55VWB24C34AA to watch list
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:19 [core.py:96] Initializing a V1 LLM engine (v0.15.2.dev7+g5b63d25a9.d20260505) with config: model='meta-llama/Llama-3.1-8B-Instruct', speculative_config=None, tokenizer='meta-llama/Llama-3.1-8B-Instruct', skip_tokenizer_init=False, tokenizer_mode=auto, revision=None, tokenizer_revision=None, trust_remote_code=True, dtype=torch.bfloat16, max_seq_len=131072, download_dir=None, load_format=auto, tensor_parallel_size=1, pipeline_parallel_size=1, data_parallel_size=1, disable_custom_all_reduce=False, quantization=None, enforce_eager=True, enable_return_routed_experts=False, kv_cache_dtype=auto, device_config=cuda, structured_outputs_config=StructuredOutputsConfig(backend='auto', disable_fallback=False, disable_any_whitespace=False, disable_additional_properties=False, reasoning_parser='', reasoning_parser_plugin='', enable_in_reasoning=False), observability_config=ObservabilityConfig(show_hidden_metrics_for_version=None, otlp_traces_endpoint=None, collect_detailed_traces=None, kv_cache_metrics=False, kv_cache_metrics_sample=0.01, cudagraph_metrics=False, enable_layerwise_nvtx_tracing=False, enable_mfu_metrics=False, enable_mm_processor_stats=False, enable_logging_iteration_details=False), seed=0, served_model_name=meta-llama/Llama-3.1-8B-Instruct, enable_prefix_caching=True, enable_chunked_prefill=True, pooler_config=None, compilation_config={'level': None, 'mode': <CompilationMode.NONE: 0>, 'debug_dump_path': None, 'cache_dir': '', 'compile_cache_save_format': 'binary', 'backend': 'inductor', 'custom_ops': ['all', '+sparse_attn_indexer'], 'splitting_ops': [], 'compile_mm_encoder': False, 'compile_sizes': [], 'compile_ranges_split_points': [16384], 'inductor_compile_config': {'enable_auto_functionalized_v2': False, 'combo_kernels': True, 'benchmark_combo_kernel': True}, 'inductor_passes': {}, 'cudagraph_mode': <CUDAGraphMode.NONE: 0>, 'cudagraph_num_of_warmups': 0, 'cudagraph_capture_sizes': [], 'cudagraph_copy_inputs': False, 'cudagraph_specialize_lora': True, 'use_inductor_graph_partition': False, 'pass_config': {'fuse_norm_quant': False, 'fuse_act_quant': False, 'fuse_attn_quant': False, 'eliminate_noops': False, 'enable_sp': False, 'fuse_gemm_comms': False, 'fuse_allreduce_rms': False}, 'max_cudagraph_capture_size': 0, 'dynamic_shapes_config': {'type': <DynamicShapesType.BACKED: 'backed'>, 'evaluate_guards': False, 'assume_32_bit_indexing': True}, 'local_cache_dir': None, 'static_all_moe_layers': []}
[0;36m(EngineCore_DP0 pid=91640)[0;0m [aiter] import [module_aiter_enum] under /usr/local/lib/python3.12/dist-packages/aiter/jit/module_aiter_enum.so
[0;36m(EngineCore_DP0 pid=91640)[0;0m [2026-05-05 04:47:22] INFO core.py:477: import [module_aiter_enum] under /usr/local/lib/python3.12/dist-packages/aiter/jit/module_aiter_enum.so
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:23 [wrapper.py:164] Torch profiling enabled. Traces will be saved to: /workspace/vllm/tools/analysis_tools/kv_cache/kv_access_trace/llama3-8B_kv_read
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:23 [parallel_state.py:1212] world_size=1 rank=0 local_rank=0 distributed_init_method=tcp://172.17.0.2:47571 backend=nccl
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:23 [parallel_state.py:1423] rank 0 in world size 1 is assigned as DP rank 0, PP rank 0, PCP rank 0, TP rank 0, EP rank N/A
>>>>>>>> HSA intercept registered.
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:23 [gpu_model_runner.py:4033] Starting to load model meta-llama/Llama-3.1-8B-Instruct...
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:24 [rocm.py:338] Using Triton Attention backend.
[0;36m(EngineCore_DP0 pid=91640)[0;0m WARNING 05-05 04:47:24 [compilation.py:1078] Op 'sparse_attn_indexer' not present in model, enabling with '+sparse_attn_indexer' has no effect
[0;36m(EngineCore_DP0 pid=91640)[0;0m
Loading safetensors checkpoint shards:   0% Completed | 0/4 [00:00<?, ?it/s]
[0;36m(EngineCore_DP0 pid=91640)[0;0m
Loading safetensors checkpoint shards:  25% Completed | 1/4 [00:01<00:03,  1.01s/it]
[0;36m(EngineCore_DP0 pid=91640)[0;0m
Loading safetensors checkpoint shards:  50% Completed | 2/4 [00:02<00:02,  1.08s/it]
[0;36m(EngineCore_DP0 pid=91640)[0;0m
Loading safetensors checkpoint shards:  75% Completed | 3/4 [00:02<00:00,  1.28it/s]
[0;36m(EngineCore_DP0 pid=91640)[0;0m
Loading safetensors checkpoint shards: 100% Completed | 4/4 [00:03<00:00,  1.17it/s]
[0;36m(EngineCore_DP0 pid=91640)[0;0m
Loading safetensors checkpoint shards: 100% Completed | 4/4 [00:03<00:00,  1.13it/s]
[0;36m(EngineCore_DP0 pid=91640)[0;0m
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:28 [default_loader.py:291] Loading weights took 3.69 seconds
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:29 [gpu_model_runner.py:4130] Model loading took 15.05 GiB memory and 4.666288 seconds
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:32 [gpu_worker.py:356] Available KV cache memory: 209.97 GiB
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:32 [kv_cache_utils.py:1307] GPU KV cache size: 1,720,096 tokens
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:32 [kv_cache_utils.py:1312] Maximum concurrency for 131,072 tokens per request: 13.12x
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:32 [core.py:272] init engine (profile, create kv cache, warmup model) took 3.11 seconds
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:33 [vllm.py:624] Asynchronous scheduling is enabled.
[0;36m(EngineCore_DP0 pid=91640)[0;0m WARNING 05-05 04:47:33 [vllm.py:669] Inductor compilation was disabled by user settings, optimizations settings that are only active during inductor compilation will be ignored.
[0;36m(EngineCore_DP0 pid=91640)[0;0m INFO 05-05 04:47:33 [vllm.py:762] Cudagraph is disabled under eager mode
INFO 05-05 04:47:33 [llm.py:343] Supported tasks: ['generate']
Adding requests:   0%|          | 0/2 [00:00<?, ?it/s]
Adding requests: 100%|██████████| 2/2 [00:00<00:00, 1094.12it/s]
Processed prompts:   0%|          | 0/2 [00:00<?, ?it/s, est. speed input: 0.00 toks/s, output: 0.00 toks/s]Creating: /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA/tmp.pid_91640_51fe6643-7bf8-44f4-b8d7-aa257b8d33f2
Creating: /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA/tmp.pid_91640_51fe6643-7bf8-44f4-b8d7-aa257b8d33f2
Creating: /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA/tmp.pid_91640_e4e621ff-67f9-4ea1-bfcd-db053515a8ef
Creating: /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA/tmp.pid_91640_e4e621ff-67f9-4ea1-bfcd-db053515a8ef
Creating: /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA/tmp.pid_91640_2170b6f7-ed30-4fb2-bb3b-1e73635f97a4
Creating: /root/.triton/cache/WWYY3JVXRKTVYKYEGEHS7PHD3ZC5B2LDJD2H4TIIZ5APCWPKUVBA/tmp.pid_91640_2170b6f7-ed30-4fb2-bb3b-1e73635f97a4
Running AMDGCNSubmitAddressMessage on module: LLVMDialectModule
device function module found for amdgcn-amd-amdhsa
IR pass plugin path: /workspace/omniprobe/build/lib/plugins/libAMDGCNSubmitAddressMessages-triton.so
Warning: Could not determine target architecture, defaulting to cdna2.
Warning: architecture 'unknown' has no matching bitcode. Falling back to cdna2.
ineCore: /workspace/omniprobe/triton/llvm-project/llvm/include/llvm/ADT/DenseMap.h:470: void llvm::DenseMapBase<llvm::DenseMap<llvm::APInt, std::unique_ptr<llvm::ConstantInt>>, llvm::APInt, std::unique_ptr<llvm::ConstantInt>, llvm::DenseMapInfo<APInt, void>, llvm::detail::DenseMapPair<llvm::APInt, std::unique_ptr<llvm::ConstantInt>>>::moveFromOldBuckets(BucketT *, BucketT *) [DerivedT = llvm::DenseMap<llvm::APInt, std::unique_ptr<llvm::ConstantInt>>, KeyT = llvm::APInt, ValueT = std::unique_ptr<llvm::ConstantInt>, KeyInfoT = llvm::DenseMapInfo<APInt, void>, BucketT = llvm::detail::DenseMapPair<llvm::APInt, std::unique_ptr<llvm::ConstantInt>>]: Assertion `!FoundVal && "Key already in new map?"' failed.
ERROR 05-05 04:47:39 [core_client.py:605] Engine core proc EngineCore_DP0 died unexpectedly, shutting down client.

Ctrl+C received, terminating subprocess...
Subprocess terminated, exiting...
```

**Key error:**
```
/workspace/omniprobe/triton/llvm-project/llvm/include/llvm/ADT/DenseMap.h:470: 
Assertion `!FoundVal && "Key already in new map?"' failed.
ERROR 05-05 04:47:39 [core_client.py:605] Engine core proc EngineCore_DP0 died unexpectedly, shutting down client.
```

## Additional Information

- The same error occurs with both Triton v3.4.0 and v3.6.0
- vLLM inference works perfectly without omniprobe
- The crash occurs during Triton kernel compilation when the instrumentation plugin is loaded
- Omniprobe's test suites pass successfully:
  - `./tests/run_handler_tests.sh` - All handler tests pass
  - `./tests/triton/run_test.sh` - All Triton integration tests pass

## Questions

1. Has omniprobe been tested with vLLM workloads?
2. Are there known compatibility issues with Triton v3.4.0/v3.6.0?
3. Could this be related to how vLLM configures Triton during kernel compilation?
4. Are there any workarounds or alternative approaches to instrument Triton kernels in vLLM?

We're happy to provide additional diagnostics or test different configurations if needed.
