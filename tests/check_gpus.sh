#!/bin/bash

#----------------------------------------------------------------------------
# Test how launch_cf --ngpus runs GPU steps, one per GPU, without a scheduler
# or GPUs ("make check_gpus").
#
# Generates launch_cf job scripts with --dryrun, and runs them here as PBS
# would, with a fake ${PBS_NODEFILE} and fake GPUs: the GPU ids are given in
# ${CUDA_VISIBLE_DEVICES}, as PBS may set it, or listed by a stand-in for
# nvidia-smi.  Each step writes the GPUs it sees to its log.  The command file
# has 12 steps of different lengths, run 4 at a time on one node, so in 3
# waves, and the checks are that
#   * each step sees exactly one GPU, the one the job reports it runs on;
#   * no two steps run on the same GPU at once, whether the next step starts
#     as soon as a GPU is free (the default) or with --sync-waves;
#   * --ngpus sets the resource request, and works with --waves and --nodes;
#   * launch_cf refuses GPU requests it cannot meet.
#
# Exit status: 0 = all checks passed, 1 = at least one failed
#----------------------------------------------------------------------------

SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
launch_cf="${launch_cf:-${SCRIPTDIR}/../bin/launch_cf}"
export NCAR_HOST=derecho

workdir="${SCRIPTDIR}/gpus"
rm -rf "${workdir}" && mkdir -p "${workdir}" && cd "${workdir}" || exit 1

npass=0; nfail=0
check ()
{
    local label="${1}"; shift
    if "${@}"; then
        printf ' %-6s %s\n' "[PASS]" "${label}"; npass=$((npass + 1))
    else
        printf ' %-6s %s\n' "[FAIL]" "${label}"; nfail=$((nfail + 1))
    fi
}

#------------------------------------------------------------------
# run the generated script ${1} as PBS job ${2}, a single job (not an array),
# with the mpiprocs and ompthreads its select line requests.  Any further
# arguments are environment settings for the job, e.g. CUDA_VISIBLE_DEVICES=...
run_job ()
{
    local script="${1}" seq="${2}" mpiprocs threads
    shift 2
    mpiprocs=$(sed -n 's/^#PBS -l select=.*:mpiprocs=\([0-9]*\).*/\1/p' "${script}")
    threads=$(sed -n 's/^#PBS -l select=.*:ompthreads=\([0-9]*\).*/\1/p' "${script}")
    yes "node1.test" | head -n ${mpiprocs} > ./nodefile.${seq}
    env -u PBS_ARRAY_INDEX -u PBS_ARRAY_ID -u CUDA_VISIBLE_DEVICES PBS_NODEFILE=./nodefile.${seq} \
        OMP_NUM_THREADS=${threads} PBS_JOBID="${seq}.test" "${@}" bash "${script}" > launch_cf.o${seq} 2>&1
}

# from the output of job ${1}, print:
#   <steps launched> <steps finished with status 0> <most running at once>
#   <steps started on a GPU another running step had> <steps with no GPU reported>
#   <distinct GPUs used>
# reading the reports in the order the job wrote them.
summarize ()
{
    awk '
        / launching step [0-9]+:/ { n++; if (++running > maxrun) maxrun = running }
        match($0, / step [0-9]+ runs on GPU /) {
            s = substr($0, RSTART + 6, RLENGTH - 19) + 0
            g = substr($0, RSTART + RLENGTH)
            if (g in busy && busy[g] != "") clash++
            busy[g] = s; gpu_of[s] = g; used[g] = 1
        }
        match($0, / finished  step [0-9]+: exit status /) {
            s = substr($0, RSTART + 16, RLENGTH - 30) + 0
            running--
            if ($0 ~ /: exit status 0($|,)/) ok++
            if (s in gpu_of) busy[gpu_of[s]] = ""; else nogpu++
        }
        END { for (g in used) ngpu++; printf "%d %d %d %d %d %d\n", n, ok, maxrun, clash + 0, nogpu + 0, ngpu + 0 }' "${1}"
}

# do the logs of job ${1}, of ${2} steps, each show the step saw exactly the
# one GPU the job reports it ran on?
steps_saw_their_gpu ()
{
    local out="${1}" nsteps="${2}" i reported seen seq
    seq="${out##*launch_cf.o}"
    for i in $(seq 1 ${nsteps}); do
        reported=$(sed -n "s/.* step $(printf '%05d' ${i}) runs on GPU \(.*\)$/\1/p" "${out}")
        seen=$(cat ./stdout-${seq}.test/step-$(printf '%05d' ${i}).out 2>/dev/null)
        [ -n "${reported}" -a "${seen}" = "CUDA_VISIBLE_DEVICES=${reported}" ] || return 1
    done
    return 0
}

#------------------------------------------------------------------
# 12 steps, of different lengths so that they finish out of order.  Each
# reports the GPUs it sees.
for i in $(seq 1 12); do
    echo "echo CUDA_VISIBLE_DEVICES=\${CUDA_VISIBLE_DEVICES}; sleep 0.$(( (i * 7) % 10 + 2 )) # step ${i}"
done > ./cmdfile

gpus="GPU-aaaa,GPU-bbbb,GPU-cccc,GPU-dddd"

${launch_cf} -A TEST -l walltime=0:10:00 --ngpus 4 --waves 3 --dryrun --script ./job3001.pbs ./cmdfile > ./launch_cf.3001.log 2>&1
check "--ngpus 4 --waves 3: 3 x 4 = 12 steps per node, on one node" \
    [ -n "$(grep '^steps_per_node=12$' ./job3001.pbs)" -a -z "$(grep '^#PBS -J' ./job3001.pbs)" ]
check "--ngpus 4: requests a full GPU node, 4 steps at once of 16 threads" \
    grep -q '^#PBS -l select=1:ncpus=64:mpiprocs=4:ompthreads=16:mem=487G:ngpus=4:gpu_type=a100$' ./job3001.pbs
check "--ngpus 4: the GPUs are baked into the job script" grep -q '^gpus_per_node=4$' ./job3001.pbs
check "--ngpus 4 --waves 3: launch_cf reports it" \
    grep -q "so it is given 3 x 4 = 12 steps, in 3 waves" ./launch_cf.3001.log

echo
echo "running job 3001 (12 steps on 4 GPUs given in CUDA_VISIBLE_DEVICES, in 3 waves) ..."
run_job ./job3001.pbs 3001 CUDA_VISIBLE_DEVICES=${gpus}
read -r n ok maxrun clash nogpu ngpu <<< "$(summarize ./launch_cf.o3001)"
check "default: all 12 steps ran and succeeded, at most 4 at once" [ "${n} ${ok}" = "12 12" -a ${maxrun} -le 4 ]
check "default: every step ran on a GPU, and all 4 GPUs were used"  [ ${nogpu} -eq 0 -a ${ngpu} -eq 4 ]
check "default: no step started on a GPU another step still ran on" [ ${clash} -eq 0 ]
check "default: each step saw only the GPU it ran on"              steps_saw_their_gpu ./launch_cf.o3001 12
check "default: the job reports the GPUs it was given" \
    grep -q "^GPUs: one per step, of GPU-aaaa GPU-bbbb GPU-cccc GPU-dddd (from CUDA_VISIBLE_DEVICES)$" ./launch_cf.o3001

echo
echo "running job 3002 (the same, with --sync-waves) ..."
${launch_cf} -A TEST -l walltime=0:10:00 --ngpus 4 --waves 3 --sync-waves --dryrun --script ./job3002.pbs ./cmdfile > ./launch_cf.3002.log 2>&1
run_job ./job3002.pbs 3002 CUDA_VISIBLE_DEVICES=${gpus}
read -r n ok maxrun clash nogpu ngpu <<< "$(summarize ./launch_cf.o3002)"
check "--sync-waves: all 12 steps ran and succeeded, 4 at once"    [ "${n} ${ok} ${maxrun}" = "12 12 4" ]
check "--sync-waves: no step shared a GPU, and all 4 were used"    [ ${clash} -eq 0 -a ${nogpu} -eq 0 -a ${ngpu} -eq 4 ]
check "--sync-waves: each step saw only the GPU it ran on"         steps_saw_their_gpu ./launch_cf.o3002 12

# without CUDA_VISIBLE_DEVICES, the job takes the GPUs nvidia-smi lists: a
# stand-in here, listing ${fake_gpus} of them.
mkdir -p ./bin
cat > ./bin/nvidia-smi <<'EOF'
#!/bin/bash
seq 0 $(( ${fake_gpus:-4} - 1 ))
EOF
chmod +x ./bin/nvidia-smi

echo
echo "running job 3001 again, with the GPUs from nvidia-smi ..."
run_job ./job3001.pbs 3003 PATH="${workdir}/bin:${PATH}" fake_gpus=4
read -r n ok maxrun clash nogpu ngpu <<< "$(summarize ./launch_cf.o3003)"
check "nvidia-smi: all 12 steps ran and succeeded, on GPUs 0 to 3, none shared" \
    [ "${n} ${ok} ${clash} ${nogpu} ${ngpu}" = "12 12 0 0 4" ]
check "nvidia-smi: each step saw only the GPU it ran on"            steps_saw_their_gpu ./launch_cf.o3003 12
check "nvidia-smi: the job reports the GPUs it was given" \
    grep -q "^GPUs: one per step, of 0 1 2 3 (from nvidia-smi)$" ./launch_cf.o3003

echo
echo "running job 3001 again, on a node with only 2 GPUs ..."
run_job ./job3001.pbs 3004 PATH="${workdir}/bin:${PATH}" fake_gpus=2
check "too few GPUs: the job stops before running any step" \
    [ -n "$(grep 'runs 4 GPU steps at once, one per GPU, but has only 2 GPUs (from nvidia-smi)' ./launch_cf.o3004)" \
      -a -z "$(grep ' launching step ' ./launch_cf.o3004)" ]

#------------------------------------------------------------------
# fewer GPUs per node, and the CPUs and memory that go with them
${launch_cf} -A TEST -l walltime=0:10:00 --ngpus 2 --nodes 2 --dryrun --script ./job3005.pbs ./cmdfile > ./launch_cf.3005.log 2>&1
check "--ngpus 2 --nodes 2: 6 steps per node, 2 at once, on 2 nodes" \
    [ -n "$(grep '^steps_per_node=6$' ./job3005.pbs)" -a -n "$(grep '^#PBS -J 0-1$' ./job3005.pbs)" ]
check "--ngpus 2: requests 32 CPUs, half a node's memory and 2 GPUs" \
    grep -q '^#PBS -l select=1:ncpus=32:mpiprocs=2:ompthreads=16:mem=243G:ngpus=2:gpu_type=a100$' ./job3005.pbs
echo
echo "running job 3005, element 0 (6 steps on 2 GPUs, in 3 waves) ..."
run_job ./job3005.pbs 3005 CUDA_VISIBLE_DEVICES=GPU-aaaa,GPU-bbbb
read -r n ok maxrun clash nogpu ngpu <<< "$(summarize ./launch_cf.o3005)"
check "--ngpus 2: 6 steps ran and succeeded, 2 at once, none sharing a GPU" \
    [ "${n} ${ok} ${maxrun} ${clash} ${nogpu} ${ngpu}" = "6 6 2 0 0 2" ]

${launch_cf} -A TEST -l walltime=0:10:00 --ngpus 4 --ppn 32 --nthreads 2 --mem 100G --gpu a100_40gb \
    --dryrun --script ./job3006.pbs ./cmdfile > ./launch_cf.3006.log 2>&1
check "--ngpus with --ppn, --nthreads, --mem and --gpu: they are requested as given" \
    grep -q '^#PBS -l select=1:ncpus=32:mpiprocs=4:ompthreads=2:mem=100G:ngpus=4:gpu_type=a100_40gb$' ./job3006.pbs

# a CPU job has no GPUs, and runs as before
${launch_cf} -A TEST -l walltime=0:10:00 --ppn 4 --waves 3 --dryrun --script ./job3007.pbs ./cmdfile > ./launch_cf.3007.log 2>&1
check "without --ngpus: no GPUs are requested" \
    [ -n "$(grep '^gpus_per_node=0$' ./job3007.pbs)" -a -z "$(grep '^#PBS -l select=.*ngpus' ./job3007.pbs)" ]
echo
echo "running job 3007 (12 CPU steps, 4 at once) ..."
run_job ./job3007.pbs 3007 CUDA_VISIBLE_DEVICES=${gpus}
read -r n ok maxrun clash nogpu ngpu <<< "$(summarize ./launch_cf.o3007)"
check "without --ngpus: all 12 steps ran and succeeded, 4 at once, with no GPU assigned" \
    [ "${n} ${ok} ${maxrun} ${nogpu} ${ngpu}" = "12 12 4 12 0" ]

#------------------------------------------------------------------
# GPU requests launch_cf refuses
expect_error ()
{
    local label="${1}" message="${2}" status; shift 2
    rm -f ./error.pbs
    "${launch_cf}" -A TEST -l walltime=0:10:00 --dryrun --script ./error.pbs "${@}" > ./error.log 2>&1
    status=${?}
    check "${label}" [ ${status} -ne 0 -a -n "$(grep -F -- "${message}" ./error.log)" -a ! -f ./error.pbs ]
}
echo
expect_error "--ngpus 5 is refused: a node has 4" "a Derecho GPU node has 4 GPUs" --ngpus 5 ./cmdfile
expect_error "--ngpus 0 is refused" "--ngpus must be a positive whole number" --ngpus 0 ./cmdfile
expect_error "--ngpus 4 --nthreads 32 is refused: 128 CPUs needed, 64 requested" \
    "128 CPUs, more than the 64 requested" --ngpus 4 --nthreads 32 ./cmdfile
expect_error "--ngpus 4 --ppn 128 is refused: a GPU node has 64 CPUs" "a Derecho GPU node has 64 CPUs" \
    --ngpus 4 --ppn 128 ./cmdfile
expect_error "--ngpus 4 --waves 4 is refused: the 12 steps fill only 3 waves" \
    "run fewer steps at once with --ngpus" --ngpus 4 --waves 4 ./cmdfile
expect_error "--gpu without --ngpus is refused" "--gpu h100 needs --ngpus" --gpu h100 ./cmdfile
expect_error "--ngpus on Casper is refused" "--ngpus is supported only for Derecho's GPU nodes" \
    -q casper@casper-pbs --ngpus 1 ./cmdfile

echo
if [ ${nfail} -gt 0 ]; then
    echo "Result: FAILED (${npass} passed, ${nfail} failed); see the logs in ${workdir}"
    exit 1
fi
echo "Result: PASSED (all ${npass} checks)"
exit 0
