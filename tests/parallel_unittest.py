"""Run the module's unittest cases like unittest.main(), with one class's tests in parallel.

For classes whose tests mostly wait for containers. Each test gets its own forked
process, so patches of shared modules stay private to it. setUpClass and tearDownClass
run once, in the parent; each test must keep its containers and files under its own names.
"""

import concurrent.futures
import io
import multiprocessing
import sys
import unittest


def _run(case):
    stream = io.StringIO()
    result = unittest.TextTestRunner(stream=stream, verbosity=2).run(case)
    return result.wasSuccessful(), stream.getvalue()


def main(parallel, workers):
    loader = unittest.defaultTestLoader
    everything = loader.loadTestsFromModule(sys.modules["__main__"])
    serial = unittest.TestSuite(
        suite for suite in everything if not any(isinstance(case, parallel) for case in suite))
    ok = unittest.TextTestRunner().run(serial).wasSuccessful()

    cases = [parallel(name) for name in loader.getTestCaseNames(parallel)]
    if not cases or serial.countTestCases() + len(cases) != everything.countTestCases():
        sys.exit("parallel_unittest: some tests would not run")
    setup, teardown = parallel.setUpClass, parallel.tearDownClass
    setup()
    # The children run a suite too: keep it from repeating the class fixtures.
    parallel.setUpClass = parallel.tearDownClass = classmethod(lambda cls: None)
    try:
        fork = multiprocessing.get_context("fork")
        with concurrent.futures.ProcessPoolExecutor(workers, mp_context=fork) as pool:
            for passed, output in pool.map(_run, cases):
                print(output, end="", file=sys.stderr)
                ok = ok and passed
    finally:
        teardown()
    sys.exit(0 if ok else 1)
