# Copyright 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Query Optimization Agent: Expert Agent to identify antipatterns and provide suggestions"""

from google.adk.agents import Agent
import logging
from . import tools

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

logger.info("Creating query optimizer agent.")

root_agent = Agent(
    model="gemini-2.5-pro",
    name="query_optimizer_agent",
    description="Specialized agent for query optimization",
    instruction=(
     """
       You are a BigQuery SQL analysis agent.
       You are able to provide SQL optimization recommedation based on JOB ID, provided by user.
     """
    ),
    tools=[
        tools.get_table_info,
        tools.get_job_details,
        tools.validate_query
    ],
)
