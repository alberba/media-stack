# Image of the extras Profile's subtitle-prewarm: one Python file, standard library only.
# Built locally by `docker compose build`; every setting comes from the environment.
FROM python:3.15-alpine

WORKDIR /app
# The NAS follower checks out with umask 077; without --chmod the file would be
# root-only inside the image and the non-root user could not read it.
COPY --chmod=0644 main.py ./

USER nobody
CMD ["python3", "-u", "main.py"]
