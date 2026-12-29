#include "SPFileSRBudget.hpp"
#include <cassert>
#include <cstdio>

int main() {
    using namespace sp;
    auto grid = FileSRWorkload::plan(25, 60);
    assert(grid.pairs.size() == 13 && grid.pictures == 31 && grid.largestGroup == 3);
    for (size_t i = 0; i < grid.pairs.size(); ++i) {
        const auto &p = grid.pairs[i];
        assert(p.firstUs == int64_t(i * 40000) && p.secondUs == p.firstUs + 40000);
        assert(p.phases.size() == (i % 5 == 2 ? 3 : 2));
        for (double phase : p.phases)
            assert(phase > 0 && phase < 1 && std::round(8 * phase) == 8 * phase);
    }
    assert(FileSRWorkload::plan(25, 50).largestGroup == 1);
    assert(FileSRWorkload::plan(24, 60).largestGroup == 2);
    assert(FileSRWorkload::plan(24000./1001, 120).largestGroup == 4);
    assert(FileSRWorkload::plan(30, 144).largestGroup == 5);
    assert(FileSRWorkload::plan(30, 240).pairs.empty());
    assert(FileSRWorkload::plan(NAN, 60).pairs.empty());
    assert(FileSRWorkload::plan(24, INFINITY).pairs.empty());

    // Fast and slow devices use identical admission criteria. Slow work on
    // either serial queue consumes the budget even when the other keeps up.
    assert(fileSRFits(.011, .032, 60, 25));
    assert(!fileSRFits(.016, .032, 60, 25));
    assert(!fileSRFits(.011, .038, 60, 25));
    assert(!fileSRFits(0., .032, 60, 25));
    assert(!fileSRFits(.011, INFINITY, 60, 25));
    std::vector<double> sample(25, .017);
    sample[0] = .050;
    assert(fileSRFits(fileSRServiceSeconds(sample), .033, 50, 25));
    sample[1] = .050;
    assert(!fileSRFits(fileSRServiceSeconds(sample), .033, 50, 25));
    assert(!fileSRFits(fileSRServiceSeconds({.019,.018,.019,.018}), 0, 50, 25));
    puts("PASS file SR: real phase groups, cadence bounds and concurrent pressure");
}
